import CryptoKit
import Foundation

struct GitHubRateState: Codable, Equatable, Sendable {
    let remaining: Int?
    let resetAt: Date?
}

enum GitHubAPIError: LocalizedError {
    case invalidResponse
    case unauthorized
    case rateLimited(resetAt: Date?)
    case server(status: Int, message: String)
    case graphQL([String])
    case incompleteDiscovery(expected: Int, received: Int)
    case unsafeURL
    case unsupportedMentionEndpoint(String)
    case unsafeGraphQLDocument

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "GitHub returned an unreadable response."
        case .unauthorized: "GitHub authorization is invalid or expired."
        case let .rateLimited(reset): "GitHub rate limit reached\(reset.map { "; resets \($0.formatted())" } ?? "")."
        case let .server(status, message): "GitHub request failed (\(status)): \(message)"
        case let .graphQL(messages): messages.joined(separator: "\n")
        case let .incompleteDiscovery(expected, received): "GitHub discovery was incomplete (expected \(expected), received \(received))."
        case .unsafeURL: "Refused a non-GitHub or non-HTTPS API URL."
        case let .unsupportedMentionEndpoint(shape): "Unsupported GitHub mention endpoint shape: \(shape)"
        case .unsafeGraphQLDocument: "Refused a GraphQL document that is not a read-only query."
        }
    }
}

actor GitHubAPI {
    private let token: String
    private let session: URLSession
    private let retryBaseDelay: TimeInterval
    private let decoder: JSONDecoder
    private var blockedUntil: Date?
    private(set) var rateState = GitHubRateState(remaining: nil, resetAt: nil)
    /// Points used in the GraphQL bucket. REST responses count separately and never change it.
    private(set) var pointWindows = GitHubPointWindows()
    private(set) var notificationPollInterval: TimeInterval = 60

    init(token: String, session: URLSession? = nil, retryBaseDelay: TimeInterval = 0.5) {
        self.token = token
        self.session = session ?? Self.makeSession()
        self.retryBaseDelay = retryBaseDelay
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    func viewer() async throws -> GitHubUser {
        struct ViewerEnvelope: Decodable { let data: ViewerData }
        struct ViewerData: Decodable { let viewer: Viewer }
        struct Viewer: Decodable { let id: String; let login: String }
        let envelope: ViewerEnvelope = try await graphQL(
            query: "query Viewer { viewer { id login } }",
            variables: [:]
        )
        return GitHubUser(id: envelope.data.viewer.id, login: envelope.data.viewer.login, kind: .user)
    }

    func labelCatalog(organization: String) async throws -> [GitHubLabelCatalogEntry] {
        guard organization.caseInsensitiveCompare("Keeper-Dating") == .orderedSame else {
            throw GitHubAPIError.invalidResponse
        }
        let canonicalOrganization = "Keeper-Dating"
        var repoURL = URLComponents(string: "https://api.github.com/orgs/\(canonicalOrganization)/repos")!
        repoURL.queryItems = [
            URLQueryItem(name: "type", value: "all"),
            URLQueryItem(name: "per_page", value: "100"),
            URLQueryItem(name: "sort", value: "full_name")
        ]
        var repositories: [GitHubRepositorySummary] = []
        var nextRepositoryURL: URL? = repoURL.url
        var seenRepositoryURLs = Set<URL>()
        while let url = nextRepositoryURL {
            guard seenRepositoryURLs.insert(url).inserted, seenRepositoryURLs.count <= 100 else {
                throw GitHubAPIError.invalidResponse
            }
            let page: GitHubRESTPage<[GitHubRepositorySummary]> = try await restGETPage(url: url)
            repositories.append(contentsOf: page.value)
            nextRepositoryURL = page.next
        }

        var entries: [String: GitHubLabelCatalogEntry] = [:]
        var repositoriesByLabel: [String: Set<String>] = [:]
        for repository in repositories {
            var labelsURL = URLComponents(string: "https://api.github.com/repos/\(repository.fullName)/labels")!
            labelsURL.queryItems = [URLQueryItem(name: "per_page", value: "100")]
            var nextLabelsURL: URL? = labelsURL.url
            var seenLabelURLs = Set<URL>()
            while let url = nextLabelsURL {
                guard seenLabelURLs.insert(url).inserted, seenLabelURLs.count <= 100 else {
                    throw GitHubAPIError.invalidResponse
                }
                let page: GitHubRESTPage<[GitHubRESTLabel]> = try await restGETPage(url: url)
                for label in page.value {
                    let key = ActionLabelRuleConfiguration.key(for: label.name)
                    var entry = entries[key] ?? GitHubLabelCatalogEntry(
                        key: key, name: label.name, colors: [], repositoryCount: 0
                    )
                    entry.colors.insert(label.color.uppercased())
                    let repositoryKey = repository.fullName.lowercased()
                    if repositoriesByLabel[key, default: []].insert(repositoryKey).inserted {
                        entry.repositoryCount += 1
                    }
                    entries[key] = entry
                }
                nextLabelsURL = page.next
            }
        }
        return entries.values.sorted { $0.key < $1.key }
    }

    func searchPullRequests(query: String) async throws -> [GitHubPullRequestNode] {
        var cursor: String?
        var seenCursors = Set<String>()
        var expected = 0
        var nodes: [GitHubPullRequestNode] = []
        repeat {
            var variables: [String: Any] = ["query": query]
            if let cursor { variables["cursor"] = cursor }
            let envelope: SearchEnvelope = try await graphQL(query: Self.searchQuery, variables: variables)
            expected = envelope.data.search.issueCount
            nodes.append(contentsOf: envelope.data.search.nodes.compactMap { $0.pullRequest })
            if envelope.data.search.pageInfo.hasNextPage {
                guard let next = envelope.data.search.pageInfo.endCursor,
                      seenCursors.insert(next).inserted else { throw GitHubAPIError.invalidResponse }
                cursor = next
            } else {
                cursor = nil
            }
            if nodes.count >= 1_000, nodes.count < expected { throw GitHubAPIError.incompleteDiscovery(expected: expected, received: nodes.count) }
        } while cursor != nil
        guard nodes.count == expected else {
            throw GitHubAPIError.incompleteDiscovery(expected: expected, received: nodes.count)
        }
        return nodes
    }

    /// Uses the viewer connection rather than search so old, still-open PRs are
    /// not omitted by the search API's 1,000-result ceiling or time slicing.
    func authoredOpenPullRequests() async throws -> [GitHubPullRequestNode] {
        var cursor: String?
        var seenCursors = Set<String>()
        var nodes: [GitHubPullRequestNode] = []
        repeat {
            var variables: [String: Any] = [:]
            if let cursor { variables["cursor"] = cursor }
            let envelope: ViewerPullRequestsEnvelope = try await graphQL(
                query: Self.viewerOpenPullRequestsQuery,
                variables: variables
            )
            let page = envelope.data.viewer.pullRequests
            nodes.append(contentsOf: page.nodes)
            if page.pageInfo.hasNextPage {
                guard let next = page.pageInfo.endCursor,
                      seenCursors.insert(next).inserted else { throw GitHubAPIError.invalidResponse }
                cursor = next
            } else {
                cursor = nil
            }
        } while cursor != nil
        return Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { old, new in
            old.updatedAt >= new.updatedAt ? old : new
        }).map(\.value)
    }

    func actionPullRequests(
        configuration: ActionNotificationConfiguration,
        candidateIDs: Set<String>,
        knownApplications: [String: [String: ActionLabelApplication]] = [:],
        knownPullRequestUpdatedAt: [String: Date] = [:]
    ) async throws -> GitHubActionDiscovery {
        let configuration = try configuration.validated()
        guard !configuration.enabledRules.isEmpty else {
            return GitHubActionDiscovery(pullRequests: [], searchDisagreementCount: 0)
        }

        var searchNodes: [String: GitHubPullRequestNode] = [:]
        for labels in try configuration.searchLabelGroups() {
            for node in try await searchPullRequests(labels: labels, configuration: configuration) {
                searchNodes[node.id] = node
            }
        }
        let allIDs = Set(searchNodes.keys).union(candidateIDs)
        // A hundred IDs is the most GitHub accepts, and costs the same single point as one.
        let chunks = allIDs.sorted().chunked(into: 100)
        var direct: [GitHubActionPullRequest] = []
        for batch in chunks.chunked(into: 6) {
            let pulls = try await withThrowingTaskGroup(
                of: [GitHubActionPullRequest].self,
                returning: [[GitHubActionPullRequest]].self
            ) { group in
                for chunk in batch {
                    group.addTask { [self] in
                        try await directActionPullRequests(
                            ids: chunk,
                            configuration: configuration,
                            knownApplications: knownApplications,
                            knownPullRequestUpdatedAt: knownPullRequestUpdatedAt
                        )
                    }
                }
                var results: [[GitHubActionPullRequest]] = []
                for try await result in group { results.append(result) }
                return results
            }
            direct.append(contentsOf: pulls.flatMap { $0 })
        }

        let directIDs = Set(direct.map(\.id))
        let disagreement = searchNodes.keys.filter { !directIDs.contains($0) }.count
            + directIDs.filter { !searchNodes.keys.contains($0) }.count
        return GitHubActionDiscovery(
            pullRequests: direct.sorted { ($0.repository, $0.number) < ($1.repository, $1.number) },
            searchDisagreementCount: disagreement
        )
    }

    /// Bisects the labels when their combined matches exceed what one search can return.
    private func searchPullRequests(
        labels: [String],
        configuration: ActionNotificationConfiguration
    ) async throws -> [GitHubPullRequestNode] {
        do {
            return try await searchPullRequests(query: configuration.searchQuery(labels: labels))
        } catch GitHubAPIError.incompleteDiscovery where labels.count > 1 {
            let middle = labels.count / 2
            let first = try await searchPullRequests(labels: Array(labels[..<middle]), configuration: configuration)
            let second = try await searchPullRequests(labels: Array(labels[middle...]), configuration: configuration)
            return first + second
        }
    }

    private func directActionPullRequests(
        ids: [String],
        configuration: ActionNotificationConfiguration,
        knownApplications: [String: [String: ActionLabelApplication]],
        knownPullRequestUpdatedAt: [String: Date]
    ) async throws -> [GitHubActionPullRequest] {
        guard !ids.isEmpty else { return [] }
        let envelope: ActionNodesEnvelope = try await graphQL(
            query: Self.actionNodesQuery,
            variables: ["ids": ids]
        )
        var result: [GitHubActionPullRequest] = []
        for pull in envelope.data.nodes.compactMap({ $0 }) {
            guard pull.state == "OPEN",
                  pull.repository.nameWithOwner.split(separator: "/").first.map(String.init)?
                    .caseInsensitiveCompare(configuration.organization) == .orderedSame,
                  GitHubPullRequestURL.isSafe(pull.url) else { continue }
            guard !pull.labels.pageInfo.hasNextPage else {
                throw GitHubAPIError.incompleteDiscovery(expected: pull.labels.nodes.count + 1, received: pull.labels.nodes.count)
            }

            let rulesByName = Dictionary(
                uniqueKeysWithValues: configuration.enabledRules.map { ($0.labelName.lowercased(), $0) }
            )
            let current = pull.labels.nodes.compactMap { label -> (ActionLabelRuleConfiguration, ActionLabelNode)? in
                guard let rule = rulesByName[label.name.lowercased()] else { return nil }
                return (rule, label)
            }
            guard !current.isEmpty else { continue }

            let knownByLabel = knownApplications[pull.id] ?? [:]
            let knownIdentityMatchesCurrent = current.allSatisfy { rule, label in
                guard let known = knownByLabel[label.id] else { return false }
                return known.labelKey == rule.id
                    && known.labelName.caseInsensitiveCompare(label.name) == .orderedSame
            }
            let sourceUnchanged = knownPullRequestUpdatedAt[pull.id] == pull.updatedAt
            var transitions: [ActionLabelTransition] = []
            let identityVerified = sourceUnchanged && knownIdentityMatchesCurrent
            var transitionLookupSucceeded = false
            if !identityVerified {
                do {
                    transitions = try await actionTransitions(
                        id: pull.id,
                        matching: Set(current.map { $0.1.id })
                    )
                    transitionLookupSucceeded = true
                } catch GitHubAPIError.unauthorized {
                    throw GitHubAPIError.unauthorized
                } catch {
                    // Current labels, not transition history, are the visibility
                    // authority. A delayed or malformed timeline must not hide a
                    // label or preserve a removed one. Leave the identity unverified
                    // so a later poll retries the enrichment.
                    transitions = []
                }
            }

            var applications: [ActionLabelApplication] = []
            var allApplicationsResolved = identityVerified || transitionLookupSucceeded
            for (rule, label) in current {
                let latest = transitions
                    .filter { $0.label.id == label.id }
                    .max { $0.createdAt < $1.createdAt }
                guard label.color.range(of: #"^[0-9A-Fa-f]{6}$"#, options: .regularExpression) != nil else {
                    throw GitHubAPIError.invalidResponse
                }
                let known = knownByLabel[label.id].flatMap { application in
                    application.labelKey == rule.id
                        && application.labelName.caseInsensitiveCompare(label.name) == .orderedSame
                        ? application : nil
                }
                let resolved: (eventID: String, appliedAt: Date)
                if identityVerified, let known {
                    resolved = (known.labelEventID, known.appliedAt)
                } else if let latest, latest.typeName == "LabeledEvent" {
                    if let known,
                       latest.id == known.labelEventID
                        || (known.labelEventID.hasPrefix("current:") && latest.createdAt <= known.appliedAt) {
                        resolved = (known.labelEventID, known.appliedAt)
                    } else {
                        resolved = (latest.id, latest.createdAt)
                    }
                } else if let known {
                    // GitHub occasionally serves an older UnlabeledEvent beside a
                    // current label in large/replicated reads. Preserve the known
                    // identity and retry, but never contradict current membership.
                    resolved = (known.labelEventID, known.appliedAt)
                    allApplicationsResolved = false
                } else {
                    // A deterministic provisional identity makes a newly discovered
                    // current label visible immediately. It is upgraded only if a
                    // later, newer application event proves a distinct generation.
                    resolved = (
                        "current:\(pull.id):\(label.id):\(pull.updatedAt.timeIntervalSince1970)",
                        pull.updatedAt
                    )
                    allApplicationsResolved = false
                }
                applications.append(ActionLabelApplication(
                    pullRequestID: pull.id,
                    labelKey: rule.id,
                    labelID: label.id,
                    labelEventID: resolved.eventID,
                    labelName: label.name,
                    colorHex: label.color.uppercased(),
                    notificationLevel: rule.notificationLevel,
                    appliedAt: resolved.appliedAt,
                    seenAt: nil,
                    dismissedAt: nil
                ))
            }
            result.append(GitHubActionPullRequest(
                id: pull.id, number: pull.number, title: pull.title, url: pull.url,
                repository: pull.repository.nameWithOwner, updatedAt: pull.updatedAt,
                applications: applications,
                identityVerifiedAt: allApplicationsResolved ? pull.updatedAt : nil
            ))
        }
        return result
    }

    private func actionTransitions(
        id: String,
        matching labelIDs: Set<String>
    ) async throws -> [ActionLabelTransition] {
        let envelope: ActionTimelineEnvelope = try await graphQL(
            query: Self.actionLatestTimelineQuery,
            variables: ["id": id]
        )
        guard let node = envelope.data.node else { throw GitHubAPIError.invalidResponse }
        var transitions = node.timelineItems.nodes
        var unresolved = labelIDs.subtracting(transitions.map { $0.label.id })
        var cursor = node.timelineItems.pageInfo.hasPreviousPage
            ? node.timelineItems.pageInfo.startCursor : nil
        var seenCursors = Set<String>()
        while !unresolved.isEmpty, let currentCursor = cursor {
            guard seenCursors.insert(currentCursor).inserted else { throw GitHubAPIError.invalidResponse }
            let page = try await actionTransitionPage(id: id, before: currentCursor)
            transitions.append(contentsOf: page.nodes)
            unresolved.subtract(page.nodes.map { $0.label.id })
            cursor = page.pageInfo.hasPreviousPage ? page.pageInfo.startCursor : nil
        }
        return transitions
    }

    private func actionTransitionPage(id: String, before: String) async throws -> ActionTimelineConnection {
        let envelope: ActionTimelineEnvelope = try await graphQL(
            query: Self.actionTimelineQuery,
            variables: ["id": id, "before": before]
        )
        guard let node = envelope.data.node else { throw GitHubAPIError.invalidResponse }
        return node.timelineItems
    }

    func timeline(pullRequestID: String) async throws -> [TimelineEvent] {
        var cursor: String?
        var seenCursors = Set<String>()
        var events: [TimelineEvent] = []
        var nextSourceOrder = 0
        repeat {
            var variables: [String: Any] = ["id": pullRequestID]
            if let cursor { variables["cursor"] = cursor }
            let envelope: TimelineEnvelope = try await graphQL(query: Self.timelineQuery, variables: variables)
            guard let pull = envelope.data.node else { throw GitHubAPIError.invalidResponse }
            for node in pull.timelineItems.nodes {
                if let event = node?.event(pullRequestID: pullRequestID, sourceOrder: nextSourceOrder) {
                    events.append(event)
                }
                nextSourceOrder += 1
            }
            if pull.timelineItems.pageInfo.hasNextPage {
                guard let next = pull.timelineItems.pageInfo.endCursor,
                      seenCursors.insert(next).inserted else { throw GitHubAPIError.invalidResponse }
                cursor = next
            } else {
                cursor = nil
            }
        } while cursor != nil
        return Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            .values.sorted { lhs, rhs in
                lhs.sourceOrder == rhs.sourceOrder ? lhs.id < rhs.id : lhs.sourceOrder < rhs.sourceOrder
            }
    }

    /// Reads the latest timeline of several pull requests in one request. A pull
    /// request GitHub could not fully return is left out and reported in `error`,
    /// so it cannot hold back the others; a failure of the whole request throws.
    func recentTimelines(pullRequestIDs ids: [String]) async throws -> RecentTimelineBatch {
        guard !ids.isEmpty else { return RecentTimelineBatch(updates: [], error: nil) }
        let (data, errors) = try await graphQLResponse(query: Self.recentTimelinesQuery, variables: ["ids": ids])
        let failedIndexes = errors.map(\.nodeIndex)
        guard !failedIndexes.contains(nil) else { throw GitHubAPIError.graphQL(errors.map(\.message)) }
        guard let nodes = try? decoder.decode(RecentTimelinesEnvelope.self, from: data).data.nodes,
              nodes.count == ids.count else {
            throw errors.isEmpty ? GitHubAPIError.invalidResponse : GitHubAPIError.graphQL(errors.map(\.message))
        }
        // GitHub returns nodes in the order requested, with null for one it cannot resolve.
        let updates = zip(ids, nodes).enumerated().compactMap { index, entry in
            failedIndexes.contains(index) ? nil : entry.1?.pull?.recentUpdate(pullRequestID: entry.0)
        }
        let error: GitHubAPIError? = updates.count == ids.count
            ? nil
            : errors.first.map { .graphQL([$0.message]) } ?? .invalidResponse
        return RecentTimelineBatch(updates: updates, error: error)
    }

    func notifications(since: Date?) async throws -> [GitHubNotificationThread] {
        var components = URLComponents(string: "https://api.github.com/notifications")!
        var items = [URLQueryItem(name: "all", value: "true"), URLQueryItem(name: "participating", value: "true"), URLQueryItem(name: "per_page", value: "50")]
        if let since { items.append(URLQueryItem(name: "since", value: ISO8601DateFormatter().string(from: since))) }
        components.queryItems = items
        guard let initialURL = components.url else { throw GitHubAPIError.invalidResponse }
        var nextURL: URL? = initialURL
        var seenURLs = Set<URL>()
        var threads: [GitHubNotificationThread] = []
        while let url = nextURL {
            guard isSafeAPIURL(url) else { throw GitHubAPIError.unsafeURL }
            guard seenURLs.insert(url).inserted, seenURLs.count <= 100 else { throw GitHubAPIError.invalidResponse }
            var request = authorizedRequest(url: url)
            request.httpMethod = "GET"
            let (data, response) = try await data(for: request)
            try updateAndValidate(response: response, data: data)
            guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.invalidResponse }
            if let seconds = http.value(forHTTPHeaderField: "x-poll-interval").flatMap(TimeInterval.init) {
                notificationPollInterval = max(60, seconds)
            }
            threads.append(contentsOf: try decoder.decode([GitHubNotificationThread].self, from: data))
            nextURL = try nextPageURL(from: http)
        }
        return threads
    }

    func comment(url: URL) async throws -> GitHubComment {
        guard isSafeAPIURL(url) else { throw GitHubAPIError.unsafeURL }
        return try await restGET(url: url)
    }

    func mentionContents(thread: GitHubNotificationThread) async throws -> [GitHubMentionContent] {
        guard let pullURL = thread.subject.url,
              isSafeAPIURL(pullURL),
              let number = Int(pullURL.lastPathComponent) else { throw GitHubAPIError.unsafeURL }
        let nameParts = thread.repository.fullName.split(separator: "/", omittingEmptySubsequences: true)
        guard nameParts.count == 2 else { throw GitHubAPIError.invalidResponse }

        if let latestCommentURL = thread.subject.latestCommentURL {
            guard isSafeAPIURL(latestCommentURL) else { throw GitHubAPIError.unsafeURL }
            guard let source = mentionSource(
                for: latestCommentURL,
                pullNumber: number
            ) else {
                throw GitHubAPIError.unsupportedMentionEndpoint(sanitizedEndpointShape(latestCommentURL))
            }
            if source == .pullRequest {
                let pull: GitHubPullContent = try await restGET(url: latestCommentURL)
                return pull.mentionContent(number: number).map { [$0] } ?? []
            }
            let content: GitHubBodyContent = try await restGET(url: latestCommentURL)
            return content.mentionContent(source: source).map { [$0] } ?? []
        }

        // When GitHub provides no comment source, the notification can only be
        // verified against the PR body. Its body digest is stable across unrelated
        // updated_at changes, preventing false reactivation.
        let pull: GitHubPullContent = try await restGET(url: pullURL)
        return pull.mentionContent(number: number).map { [$0] } ?? []
    }

    private func restGET<T: Decodable>(url: URL) async throws -> T {
        var request = authorizedRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await data(for: request)
        try updateAndValidate(response: response, data: data)
        return try decoder.decode(T.self, from: data)
    }

    private func restGETPage<T: Decodable>(url: URL) async throws -> GitHubRESTPage<T> {
        var request = authorizedRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await data(for: request)
        try updateAndValidate(response: response, data: data)
        guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.invalidResponse }
        return GitHubRESTPage(
            value: try decoder.decode(T.self, from: data),
            next: try nextPageURL(from: http)
        )
    }

    private func mentionSource(
        for url: URL,
        pullNumber: Int
    ) -> GitHubMentionSource? {
        guard isSafeAPIURL(url) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        // The repository in a notification URL can retain its pre-rename spelling.
        // GitHub is the authenticated source, so constrain host and endpoint shape
        // without requiring its path to equal the current full_name byte-for-byte.
        guard parts.count >= 4, parts[0].caseInsensitiveCompare("repos") == .orderedSame else { return nil }
        let suffix = Array(parts.dropFirst(3))
        if suffix.count == 3, suffix[0] == "issues", suffix[1] == "comments", Int(suffix[2]) != nil {
            return .issueComment
        }
        if suffix.count == 3, suffix[0] == "pulls", suffix[1] == "comments", Int(suffix[2]) != nil {
            return .reviewComment
        }
        if suffix.count == 4, suffix[0] == "pulls", Int(suffix[1]) == pullNumber,
           suffix[2] == "reviews", Int(suffix[3]) != nil {
            return .review
        }
        if suffix.count == 2, suffix[0] == "comments", Int(suffix[1]) != nil {
            return .commitComment
        }
        if suffix.count == 2, suffix[0] == "pulls", Int(suffix[1]) == pullNumber {
            return .pullRequest
        }
        return nil
    }

    private func sanitizedEndpointShape(_ url: URL) -> String {
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0].caseInsensitiveCompare("repos") == .orderedSame else {
            return "/unsupported"
        }
        let suffix = parts.dropFirst(3).map { Int($0) == nil ? $0 : ":id" }
        return "/repos/:owner/:repository/" + suffix.joined(separator: "/")
    }

    private func graphQL<T: Decodable>(query: String, variables: [String: Any]) async throws -> T {
        let (data, errors) = try await graphQLResponse(query: query, variables: variables)
        guard errors.isEmpty else { throw GitHubAPIError.graphQL(errors.map(\.message)) }
        return try decoder.decode(T.self, from: data)
    }

    /// Returns GraphQL errors beside the body for callers that can use partial data.
    private func graphQLResponse(
        query: String,
        variables: [String: Any]
    ) async throws -> (data: Data, errors: [GraphQLErrors.Item]) {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("query") else {
            throw GitHubAPIError.unsafeGraphQLDocument
        }
        var request = authorizedRequest(url: URL(string: "https://api.github.com/graphql")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await data(for: request)
        if let usage = (response as? HTTPURLResponse).flatMap(GitHubPointUsage.init(response:)) {
            pointWindows.record(usage)
        }
        try updateAndValidate(response: response, data: data)
        let errors = (try? decoder.decode(GraphQLErrors.self, from: data))?.errors ?? []
        if !errors.isEmpty,
           rateState.remaining == 0 || errors.contains(where: { Self.isRateLimitMessage($0.message) }) {
            let retryAt = blockRequests(until: rateState.resetAt)
            throw GitHubAPIError.rateLimited(resetAt: retryAt)
        }
        return (data, errors)
    }

    private func authorizedRequest(url: URL) -> URLRequest {
        // GitHub is the authority for every refresh. In particular, action-label
        // removals must not be hidden by a cached GraphQL POST response.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Codepulse/0.1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        for attempt in 0..<4 {
            try validateRequestTiming()
            do {
                return try await session.data(for: request)
            } catch let error as URLError where attempt < 3 && Self.isTransient(error) {
                let delay = retryBaseDelay * pow(2, Double(attempt))
                if delay > 0 {
                    try await Task.sleep(for: .seconds(delay))
                }
            }
        }
        throw URLError(.unknown)
    }

    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed, .secureConnectionFailed:
            true
        default:
            false
        }
    }

    private func updateAndValidate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.invalidResponse }
        let remaining = http.value(forHTTPHeaderField: "x-ratelimit-remaining").flatMap(Int.init)
        let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
        let retryAt = http.value(forHTTPHeaderField: "retry-after")
            .flatMap(TimeInterval.init)
            .flatMap { $0.isFinite && $0 >= 0 ? Date().addingTimeInterval($0) : nil }
        rateState = GitHubRateState(remaining: remaining, resetAt: retryAt ?? reset)
        if remaining == 0 { _ = blockRequests(until: reset) }
        if http.statusCode == 401 { throw GitHubAPIError.unauthorized }
        if http.statusCode == 403 || http.statusCode == 429 {
            let message = (try? decoder.decode(GitHubErrorMessage.self, from: data).message) ?? "Unknown error"
            if remaining == 0 || retryAt != nil || http.statusCode == 429 || Self.isRateLimitMessage(message) {
                let blockedUntil = blockRequests(until: retryAt ?? reset)
                throw GitHubAPIError.rateLimited(resetAt: blockedUntil)
            }
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? decoder.decode(GitHubErrorMessage.self, from: data).message) ?? "Unknown error"
            throw GitHubAPIError.server(status: http.statusCode, message: message)
        }
    }

    private static func isRateLimitMessage(_ message: String) -> Bool {
        let normalized = message.lowercased()
        return normalized.contains("rate limit") || normalized.contains("abuse detection")
    }

    private func validateRequestTiming(now: Date = Date()) throws {
        guard let blockedUntil else { return }
        if blockedUntil > now { throw GitHubAPIError.rateLimited(resetAt: blockedUntil) }
        self.blockedUntil = nil
    }

    @discardableResult
    private func blockRequests(until suggestedDate: Date?, now: Date = Date()) -> Date {
        let futureSuggestion = suggestedDate.flatMap { $0 > now ? $0 : nil }
        let retryAt = futureSuggestion ?? now.addingTimeInterval(60)
        let result = max(blockedUntil ?? .distantPast, retryAt)
        blockedUntil = result
        rateState = GitHubRateState(remaining: rateState.remaining, resetAt: result)
        return result
    }

    private func nextPageURL(from response: HTTPURLResponse) throws -> URL? {
        guard let link = response.value(forHTTPHeaderField: "Link") else { return nil }
        for entry in link.split(separator: ",") {
            let parts = entry.split(separator: ";", omittingEmptySubsequences: true)
            guard parts.dropFirst().contains(where: { $0.trimmingCharacters(in: .whitespaces) == #"rel="next""# }) else {
                continue
            }
            let value = parts[0].trimmingCharacters(in: .whitespaces)
            guard value.first == "<", value.last == ">",
                  let url = URL(string: String(value.dropFirst().dropLast())),
                  isSafeAPIURL(url) else { throw GitHubAPIError.unsafeURL }
            return url
        }
        return nil
    }

    private func isSafeAPIURL(_ url: URL) -> Bool {
        url.scheme == "https"
            && url.host == "api.github.com"
            && (url.port == nil || url.port == 443)
            && url.user == nil
            && url.password == nil
    }

    private static let searchQuery = #"""
    query SearchPullRequests($query: String!, $cursor: String) {
      search(type: ISSUE, query: $query, first: 100, after: $cursor) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes {
          __typename
          ... on PullRequest {
            id number title url createdAt updatedAt isDraft state mergedAt closedAt
            author { __typename login ... on User { id } }
            repository { nameWithOwner }
          }
        }
      }
    }
    """#

    private static let viewerOpenPullRequestsQuery = #"""
    query ViewerOpenPullRequests($cursor: String) {
      viewer {
        pullRequests(first: 100, after: $cursor, states: [OPEN], orderBy: {field: UPDATED_AT, direction: DESC}) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id number title url createdAt updatedAt isDraft state mergedAt closedAt
            author { __typename login ... on User { id } }
            repository { nameWithOwner }
          }
        }
      }
    }
    """#

    private static let timelineQuery = #"""
    query PullRequestTimeline($id: ID!, $cursor: String) {
      node(id: $id) {
        ... on PullRequest {
          timelineItems(first: 100, after: $cursor, itemTypes: [ASSIGNED_EVENT, UNASSIGNED_EVENT, REVIEW_REQUESTED_EVENT, REVIEW_REQUEST_REMOVED_EVENT, REVIEW_DISMISSED_EVENT, PULL_REQUEST_REVIEW, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, REOPENED_EVENT, MERGED_EVENT, CLOSED_EVENT]) {
            pageInfo { hasNextPage endCursor }
            nodes {
              __typename
              ... on AssignedEvent { id createdAt assignee { __typename ... on User { id login } ... on Bot { id login } } }
              ... on UnassignedEvent { id createdAt assignee { __typename ... on User { id login } ... on Bot { id login } } }
              ... on ReviewRequestedEvent { id createdAt requestedReviewer { __typename ... on User { id login } ... on Bot { id login } } }
              ... on ReviewRequestRemovedEvent { id createdAt requestedReviewer { __typename ... on User { id login } ... on Bot { id login } } }
              ... on PullRequestReview { id submittedAt state author { __typename login ... on User { id } } }
              ... on ReviewDismissedEvent {
                id createdAt previousReviewState
                review { id submittedAt author { __typename login ... on User { id } } }
              }
              ... on ReadyForReviewEvent { id createdAt }
              ... on ConvertToDraftEvent { id createdAt }
              ... on ReopenedEvent { id createdAt }
              ... on MergedEvent { id createdAt }
              ... on ClosedEvent { id createdAt }
            }
          }
        }
      }
    }
    """#

    private static let recentTimelinesQuery = #"""
    query PullRequestRecentTimelines($ids: [ID!]!) {
      nodes(ids: $ids) {
        ... on PullRequest {
          updatedAt isDraft state mergedAt closedAt
          timelineItems(last: 100, itemTypes: [ASSIGNED_EVENT, UNASSIGNED_EVENT, REVIEW_REQUESTED_EVENT, REVIEW_REQUEST_REMOVED_EVENT, REVIEW_DISMISSED_EVENT, PULL_REQUEST_REVIEW, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, REOPENED_EVENT, MERGED_EVENT, CLOSED_EVENT]) {
            pageInfo { hasNextPage endCursor }
            nodes {
              __typename
              ... on AssignedEvent { id createdAt assignee { __typename ... on User { id login } ... on Bot { id login } } }
              ... on UnassignedEvent { id createdAt assignee { __typename ... on User { id login } ... on Bot { id login } } }
              ... on ReviewRequestedEvent { id createdAt requestedReviewer { __typename ... on User { id login } ... on Bot { id login } } }
              ... on ReviewRequestRemovedEvent { id createdAt requestedReviewer { __typename ... on User { id login } ... on Bot { id login } } }
              ... on PullRequestReview { id submittedAt state author { __typename login ... on User { id } } }
              ... on ReviewDismissedEvent {
                id createdAt previousReviewState
                review { id submittedAt author { __typename login ... on User { id } } }
              }
              ... on ReadyForReviewEvent { id createdAt }
              ... on ConvertToDraftEvent { id createdAt }
              ... on ReopenedEvent { id createdAt }
              ... on MergedEvent { id createdAt }
              ... on ClosedEvent { id createdAt }
            }
          }
        }
      }
    }
    """#

    private static let actionNodesQuery = #"""
    query ActionPullRequests($ids: [ID!]!) {
      nodes(ids: $ids) {
        ... on PullRequest {
          id number title url updatedAt state isDraft
          repository { nameWithOwner }
          labels(first: 100) {
            pageInfo { hasNextPage endCursor hasPreviousPage startCursor }
            nodes { id name color }
          }
        }
      }
    }
    """#

    private static let actionLatestTimelineQuery = #"""
    query ActionPullRequestLatestTimeline($id: ID!) {
      node(id: $id) {
        ... on PullRequest {
          timelineItems(last: 100, itemTypes: [LABELED_EVENT, UNLABELED_EVENT]) {
            pageInfo { hasNextPage endCursor hasPreviousPage startCursor }
            nodes {
              __typename
              ... on LabeledEvent { id createdAt label { id name color } }
              ... on UnlabeledEvent { id createdAt label { id name color } }
            }
          }
        }
      }
    }
    """#

    private static let actionTimelineQuery = #"""
    query ActionPullRequestTimeline($id: ID!, $before: String!) {
      node(id: $id) {
        ... on PullRequest {
          timelineItems(last: 100, before: $before, itemTypes: [LABELED_EVENT, UNLABELED_EVENT]) {
            pageInfo { hasNextPage endCursor hasPreviousPage startCursor }
            nodes {
              __typename
              ... on LabeledEvent { id createdAt label { id name color } }
              ... on UnlabeledEvent { id createdAt label { id name color } }
            }
          }
        }
      }
    }
    """#

}

private struct GraphQLErrors: Decodable {
    let errors: [Item]

    struct Item: Decodable {
        let message: String
        let path: [PathComponent]?

        /// The position in a top-level `nodes(ids:)` list this error belongs to.
        var nodeIndex: Int? {
            guard let path, path.count >= 2, path[0].name == "nodes" else { return nil }
            return path[1].index
        }
    }

    struct PathComponent: Decodable {
        let name: String?
        let index: Int?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            name = try? container.decode(String.self)
            index = try? container.decode(Int.self)
        }
    }
}
private struct GitHubErrorMessage: Decodable { let message: String }

struct GitHubLabelCatalogEntry: Codable, Equatable, Identifiable, Sendable {
    let key: String
    let name: String
    var colors: Set<String>
    var repositoryCount: Int

    var id: String { key }
    var colorHex: String? { colors.sorted().first }
}

private struct GitHubRepositorySummary: Decodable {
    let fullName: String

    enum CodingKeys: String, CodingKey { case fullName = "full_name" }
}

private struct GitHubRESTLabel: Decodable {
    let name: String
    let color: String
}

private struct GitHubRESTPage<Value> {
    let value: Value
    let next: URL?
}

struct GitHubPullRequestNode: Decodable, Sendable {
    let id: String
    let number: Int
    let title: String
    let url: URL
    let createdAt: Date
    let updatedAt: Date
    let isDraft: Bool
    let state: String
    let mergedAt: Date?
    let closedAt: Date?
    let author: GitHubActor?
    let repository: Repository

    struct Repository: Decodable, Sendable { let nameWithOwner: String }
}

private struct SearchEnvelope: Decodable {
    let data: DataBody
    struct DataBody: Decodable { let search: Search }
    struct Search: Decodable { let issueCount: Int; let pageInfo: PageInfo; let nodes: [SearchNode] }
    struct SearchNode: Decodable {
        let pullRequest: GitHubPullRequestNode?
        init(from decoder: Decoder) throws { pullRequest = try? GitHubPullRequestNode(from: decoder) }
    }
}

private struct ViewerPullRequestsEnvelope: Decodable {
    let data: DataBody
    struct DataBody: Decodable { let viewer: Viewer }
    struct Viewer: Decodable { let pullRequests: PullRequests }
    struct PullRequests: Decodable { let pageInfo: PageInfo; let nodes: [GitHubPullRequestNode] }
}

private struct TimelineEnvelope: Decodable {
    let data: DataBody
    struct DataBody: Decodable { let node: Pull? }
    struct Pull: Decodable {
        let updatedAt: Date?
        let isDraft: Bool?
        let state: String?
        let mergedAt: Date?
        let closedAt: Date?
        let timelineItems: Items

        func recentUpdate(pullRequestID: String) -> RecentPullRequestUpdate? {
            guard let updatedAt, let isDraft, let state else { return nil }
            return RecentPullRequestUpdate(
                id: pullRequestID,
                updatedAt: updatedAt,
                isDraft: isDraft,
                state: state,
                mergedAt: mergedAt,
                closedAt: closedAt,
                events: timelineItems.nodes.enumerated().compactMap { sourceOrder, node in
                    node?.event(pullRequestID: pullRequestID, sourceOrder: sourceOrder)
                }
            )
        }
    }
    struct Items: Decodable { let pageInfo: PageInfo; let nodes: [GitHubTimelineNode?] }
}

private struct RecentTimelinesEnvelope: Decodable {
    let data: DataBody
    struct DataBody: Decodable { let nodes: [Node?] }
    struct Node: Decodable {
        let pull: TimelineEnvelope.Pull?
        init(from decoder: Decoder) throws { pull = try? TimelineEnvelope.Pull(from: decoder) }
    }
}

struct RecentTimelineBatch: Sendable {
    let updates: [RecentPullRequestUpdate]
    let error: GitHubAPIError?
}

struct RecentPullRequestUpdate: Sendable {
    let id: String
    let updatedAt: Date
    let isDraft: Bool
    let state: String
    let mergedAt: Date?
    let closedAt: Date?
    let events: [TimelineEvent]
}

private struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }

struct GitHubActionDiscovery: Sendable {
    let pullRequests: [GitHubActionPullRequest]
    let searchDisagreementCount: Int
}

struct GitHubActionPullRequest: Sendable {
    let id: String
    let number: Int
    let title: String
    let url: URL
    let repository: String
    let updatedAt: Date
    let applications: [ActionLabelApplication]
    let identityVerifiedAt: Date?
}

private struct ActionNodesEnvelope: Decodable {
    let data: Body
    struct Body: Decodable { let nodes: [ActionPullRequestNode?] }
}

private struct ActionTimelineEnvelope: Decodable {
    let data: Body
    struct Body: Decodable { let node: Node? }
    struct Node: Decodable { let timelineItems: ActionTimelineConnection }
}

private struct ActionPullRequestNode: Decodable {
    let id: String
    let number: Int
    let title: String
    let url: URL
    let updatedAt: Date
    let state: String
    let isDraft: Bool
    let repository: GitHubPullRequestNode.Repository
    let labels: ActionLabelConnection
}

private struct ActionLabelConnection: Decodable {
    let pageInfo: ActionPageInfo
    let nodes: [ActionLabelNode]
}

private struct ActionTimelineConnection: Decodable {
    let pageInfo: ActionPageInfo
    let nodes: [ActionLabelTransition]
}

private struct ActionPageInfo: Decodable {
    let hasNextPage: Bool
    let endCursor: String?
    let hasPreviousPage: Bool
    let startCursor: String?
}

private struct ActionLabelNode: Decodable {
    let id: String
    let name: String
    let color: String
}

private struct ActionLabelTransition: Decodable {
    let typeName: String
    let id: String
    let createdAt: Date
    let label: ActionLabelNode
    enum CodingKeys: String, CodingKey { case typeName = "__typename", id, createdAt, label }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

struct GitHubActor: Decodable, Sendable {
    let typeName: String
    let id: String?
    let login: String?
    let name: String?
    let slug: String?

    enum CodingKeys: String, CodingKey { case typeName = "__typename", id, login, name, slug }

    var user: GitHubUser? {
        let kind: GitHubActorKind = switch typeName {
        case "User": .user
        case "Bot": .bot
        case "Team": .team
        case "Mannequin": .mannequin
        case "EnterpriseTeam": .enterpriseTeam
        default: .unknown
        }
        guard let id else { return nil }
        return GitHubUser(id: id, login: login ?? slug ?? name ?? "unknown", kind: kind)
    }
}

private struct GitHubTimelineNode: Decodable {
    let typeName: String
    let id: String
    let createdAt: Date?
    let submittedAt: Date?
    let state: String?
    let assignee: GitHubActor?
    let requestedReviewer: GitHubActor?
    let author: GitHubActor?
    let previousReviewState: String?
    let review: DismissedReview?

    struct DismissedReview: Decodable {
        let id: String
        let submittedAt: Date?
        let author: GitHubActor?
    }

    enum CodingKeys: String, CodingKey {
        case typeName = "__typename", id, createdAt, submittedAt, state, assignee, requestedReviewer, author,
             previousReviewState, review
    }

    func event(pullRequestID: String, sourceOrder: Int) -> TimelineEvent? {
        let date = submittedAt ?? createdAt
        let kind: TimelineEventKind?
        switch typeName {
        case "AssignedEvent": kind = assignee?.user.map(TimelineEventKind.assigned)
        case "UnassignedEvent": kind = assignee?.user.map(TimelineEventKind.unassigned)
        case "ReviewRequestedEvent": kind = requestedReviewer?.user.map(TimelineEventKind.reviewRequested)
        case "ReviewRequestRemovedEvent": kind = requestedReviewer?.user.map(TimelineEventKind.reviewRequestRemoved)
        case "PullRequestReview":
            guard let reviewer = author?.user,
                  let normalized = Self.decisionState(from: state) else { return nil }
            kind = .reviewed(reviewer: reviewer, state: normalized)
        case "ReviewDismissedEvent":
            guard let review,
                  let reviewer = review.author?.user,
                  let submittedAt = review.submittedAt else { return nil }
            guard let normalized = Self.decisionState(from: previousReviewState) else { return nil }
            return TimelineEvent(
                id: review.id,
                pullRequestID: pullRequestID,
                kind: .reviewed(reviewer: reviewer, state: normalized),
                at: submittedAt,
                sourceOrder: sourceOrder
            )
        case "ReadyForReviewEvent": kind = .readyForReview
        case "ConvertToDraftEvent": kind = .convertedToDraft
        case "ReopenedEvent": kind = .reopened
        case "MergedEvent": kind = .merged
        case "ClosedEvent": kind = .closed
        default: kind = nil
        }
        guard let date else { return nil }
        return kind.map {
            TimelineEvent(id: id, pullRequestID: pullRequestID, kind: $0, at: date, sourceOrder: sourceOrder)
        }
    }

    private static func decisionState(from value: String?) -> ReviewDecisionState? {
        switch value {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        default: nil
        }
    }
}

struct GitHubNotificationThread: Decodable, Sendable {
    let id: String
    let reason: String
    let unread: Bool
    let updatedAt: Date
    let subject: Subject
    let repository: Repository

    struct Subject: Decodable, Sendable {
        let title: String
        let url: URL?
        let latestCommentURL: URL?
        let type: String
        enum CodingKeys: String, CodingKey { case title, url, latestCommentURL = "latest_comment_url", type }
    }
    struct Repository: Decodable, Sendable {
        let fullName: String
        let htmlURL: URL
        enum CodingKeys: String, CodingKey { case fullName = "full_name", htmlURL = "html_url" }
    }

    enum CodingKeys: String, CodingKey { case id, reason, unread, updatedAt = "updated_at", subject, repository }
}

struct GitHubComment: Decodable, Sendable {
    let id: Int
    let body: String
    let htmlURL: URL?
    enum CodingKeys: String, CodingKey { case id, body, htmlURL = "html_url" }
}

enum GitHubMentionSource: String, Sendable {
    case pullRequest
    case issueComment
    case review
    case reviewComment
    case commitComment
}

struct GitHubMentionContent: Sendable {
    let revisionID: String
    let body: String
    let authorLogin: String?
    let occurredAt: Date
}

private struct GitHubContentAuthor: Decodable {
    let login: String?
}

private struct GitHubPullContent: Decodable {
    let body: String?
    let updatedAt: Date
    let user: GitHubContentAuthor?

    enum CodingKeys: String, CodingKey {
        case body, user
        case updatedAt = "updated_at"
    }

    func mentionContent(number: Int) -> GitHubMentionContent? {
        guard let body, !body.isEmpty else { return nil }
        return GitHubMentionContent(
            revisionID: "pull:\(number):\(Self.digest(body))",
            body: body,
            authorLogin: user?.login,
            occurredAt: updatedAt
        )
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private struct GitHubBodyContent: Decodable {
    let id: Int
    let body: String?
    let user: GitHubContentAuthor?
    let createdAt: Date?
    let updatedAt: Date?
    let submittedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, body, user
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case submittedAt = "submitted_at"
    }

    func mentionContent(source: GitHubMentionSource) -> GitHubMentionContent? {
        guard let body, !body.isEmpty,
              let occurredAt = updatedAt ?? submittedAt ?? createdAt else { return nil }
        let revisionStamp = Int(occurredAt.timeIntervalSince1970)
        return GitHubMentionContent(
            revisionID: "\(source.rawValue):\(id):\(revisionStamp)",
            body: body,
            authorLogin: user?.login,
            occurredAt: occurredAt
        )
    }
}
