import Foundation
import XCTest
@testable import Codepulse

final class GitHubAPITests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testLabelCatalogCoversAllOrganizationRepositoriesAndDeduplicatesByName() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
            let path = request.url?.path ?? ""
            let payload: String
            var headers: [String: String]? = nil
            if path == "/orgs/Keeper-Dating/repos" {
                if request.url?.query?.contains("page=2") == true {
                    payload = #"[{"full_name":"Keeper-Dating/beta"}]"#
                } else {
                    payload = #"[{"full_name":"Keeper-Dating/alpha"}]"#
                    headers = ["Link": "<https://api.github.com/orgs/Keeper-Dating/repos?type=all&per_page=100&sort=full_name&page=2>; rel=\"next\""]
                }
            } else if path == "/repos/Keeper-Dating/alpha/labels" {
                if request.url?.query?.contains("page=2") == true {
                    payload = #"[{"name":"cody: decide","color":"AAAAAA"},{"name":"shared","color":"123456"}]"#
                } else {
                    payload = #"[{"name":"cody: decide","color":"B60205"}]"#
                    headers = ["Link": "<https://api.github.com/repos/Keeper-Dating/alpha/labels?per_page=100&page=2>; rel=\"next\""]
                }
            } else if path == "/repos/Keeper-Dating/beta/labels" {
                payload = #"[{"name":"CODY: DECIDE","color":"D93F0B"},{"name":"other","color":"654321"}]"#
            } else {
                XCTFail("Unexpected catalog URL: \(request.url?.absoluteString ?? "nil")")
                payload = "[]"
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let catalog = try await api.labelCatalog(organization: "keeper-dating")

        XCTAssertEqual(catalog.map(\.key), ["cody: decide", "other", "shared"])
        let decide = try XCTUnwrap(catalog.first { $0.key == "cody: decide" })
        XCTAssertEqual(decide.name, "cody: decide")
        XCTAssertEqual(decide.colors, ["AAAAAA", "B60205", "D93F0B"])
        XCTAssertEqual(decide.repositoryCount, 2)
    }

    func testAuthenticatedReadsBypassLocalResponseCaches() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(#"{"data":{"viewer":{"id":"viewer-id","login":"octocat"}}}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let viewer = try await api.viewer()

        XCTAssertEqual(viewer.login, "octocat")
    }

    func testViewerUsesReadOnlyGraphQLQuery() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/graphql")
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            XCTAssertTrue(query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("query"))
            XCTAssertFalse(query.contains("mutation"))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["x-ratelimit-remaining": "4999"])!
            let data = Data(#"{"data":{"viewer":{"id":"viewer","login":"me"}}}"#.utf8)
            return (response, data)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        let viewer = try await api.viewer()

        XCTAssertEqual(viewer.login, "me")
        let state = await api.rateState
        XCTAssertEqual(state.remaining, 4_999)
    }

    func testReadOnlyGraphQLRetriesTransientNetworkLoss() async throws {
        var attempts = 0
        StubURLProtocol.handler = { request in
            attempts += 1
            if attempts == 1 { throw URLError(.networkConnectionLost) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"data":{"viewer":{"id":"viewer","login":"me"}}}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration), retryBaseDelay: 0)

        let viewer = try await api.viewer()
        XCTAssertEqual(viewer.login, "me")
        XCTAssertEqual(attempts, 2)
    }

    func testReadOnlyGraphQLDoesNotRetryNonTransientFailure() async {
        var attempts = 0
        StubURLProtocol.handler = { _ in
            attempts += 1
            throw URLError(.userAuthenticationRequired)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration), retryBaseDelay: 0)

        do {
            _ = try await api.viewer()
            XCTFail("Expected failure")
        } catch {
            XCTAssertEqual(attempts, 1)
        }
    }

    func testRESTSecondaryRateLimitHonorsRetryAfter() async throws {
        var attempts = 0
        StubURLProtocol.handler = { request in
            attempts += 1
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: nil,
                headerFields: ["Retry-After": "120", "x-ratelimit-remaining": "4999"]
            )!
            return (response, Data(#"{"message":"You have exceeded a secondary rate limit."}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))
        let before = Date()

        do {
            _ = try await api.notifications(since: nil)
            XCTFail("Expected secondary rate limit")
        } catch let GitHubAPIError.rateLimited(resetAt) {
            let delay = try XCTUnwrap(resetAt).timeIntervalSince(before)
            XCTAssertGreaterThanOrEqual(delay, 119)
            XCTAssertLessThanOrEqual(delay, 121)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await api.notifications(since: nil)
            XCTFail("Expected local retry gate")
        } catch GitHubAPIError.rateLimited {
            XCTAssertEqual(attempts, 1, "A blocked retry must not contact GitHub")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testGraphQLRateLimitErrorUsesResetHeader() async {
        let reset = Date().addingTimeInterval(300)
        var attempts = 0
        StubURLProtocol.handler = { request in
            attempts += 1
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "x-ratelimit-remaining": "0",
                    "x-ratelimit-reset": String(Int(reset.timeIntervalSince1970))
                ]
            )!
            return (response, Data(#"{"errors":[{"message":"API rate limit exceeded"}]}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        do {
            _ = try await api.viewer()
            XCTFail("Expected GraphQL rate limit")
        } catch let GitHubAPIError.rateLimited(resetAt) {
            XCTAssertEqual(try XCTUnwrap(resetAt).timeIntervalSince1970, TimeInterval(Int(reset.timeIntervalSince1970)), accuracy: 0.001)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await api.viewer()
            XCTFail("Expected local retry gate")
        } catch GitHubAPIError.rateLimited {
            XCTAssertEqual(attempts, 1, "A blocked retry must not contact GitHub")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private static func readBodyStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    func testRefusesCommentURLOutsideGitHubAPI() async {
        let api = GitHubAPI(token: "not-a-real-token")
        do {
            _ = try await api.comment(url: URL(string: "https://example.com/comment")!)
            XCTFail("Expected unsafe URL to be rejected")
        } catch GitHubAPIError.unsafeURL {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMentionVerificationRejectsUnsupportedGitHubAPIEndpoint() async throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = Data(#"{"id":"27","unread":true,"reason":"mention","updated_at":"2026-08-06T18:00:00Z","subject":{"title":"Wrong endpoint","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/other/private/actions/runs/99","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}"#.utf8)
        let thread = try decoder.decode(GitHubNotificationThread.self, from: data)
        let api = GitHubAPI(token: "not-a-real-token")

        do {
            _ = try await api.mentionContents(thread: thread)
            XCTFail("Expected an unsupported API endpoint to be rejected")
        } catch let GitHubAPIError.unsupportedMentionEndpoint(shape) {
            XCTAssertEqual(shape, "/repos/:owner/:repository/actions/runs/:id")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMentionVerificationSupportsPullRequestBodyAsLatestSource() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/repos/o/r/pulls/27")
            let payload = #"{"id":2700,"body":"@me choose an option","updated_at":"2026-08-06T18:00:00Z","user":{"login":"alice"}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = Data(#"{"id":"27","unread":true,"reason":"mention","updated_at":"2026-08-06T18:00:00Z","subject":{"title":"Body mention","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/o/r/pulls/27","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}"#.utf8)
        let thread = try decoder.decode(GitHubNotificationThread.self, from: data)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let contents = try await api.mentionContents(thread: thread)

        XCTAssertEqual(contents.count, 1)
        XCTAssertTrue(contents[0].revisionID.hasPrefix("pull:27:"))
        XCTAssertEqual(contents[0].authorLogin, "alice")
    }

    func testNotificationsHonorServerPollingFloor() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "api.github.com")
            XCTAssertEqual(request.url?.path, "/notifications")
            let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first(where: { $0.name == "per_page" })?.value, "50")
            XCTAssertEqual(query.first(where: { $0.name == "all" })?.value, "true")
            XCTAssertEqual(query.first(where: { $0.name == "participating" })?.value, "true")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["X-Poll-Interval": "90"]
            )!
            return (response, Data("[]".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        _ = try await api.notifications(since: nil)

        let interval = await api.notificationPollInterval
        XCTAssertEqual(interval, 90)
    }

    func testNotificationsFollowOnlySafeGitHubPaginationLinks() async throws {
        var requestedPages: [String?] = []
        StubURLProtocol.handler = { request in
            let page = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value
            requestedPages.append(page)
            let headers = page == nil
                ? ["Link": #"<https://api.github.com/notifications?page=2>; rel="next""#]
                : [:]
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return (response, Data("[]".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        _ = try await api.notifications(since: nil)

        XCTAssertEqual(requestedPages, [nil, "2"])
    }

    func testNotificationsRejectUnsafePaginationLink() async {
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Link": #"<https://example.com/steal-token>; rel="next""#]
            )!
            return (response, Data("[]".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        do {
            _ = try await api.notifications(since: nil)
            XCTFail("Expected unsafe pagination URL to be rejected")
        } catch GitHubAPIError.unsafeURL {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDecodesSearchAndTimelineContracts() async throws {
        StubURLProtocol.handler = { request in
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            let payload: String
            if query.contains("SearchPullRequests") {
                payload = #"{"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequest","id":"pr","number":7,"title":"Title","url":"https://github.com/o/r/pull/7","createdAt":"2026-08-01T12:00:00Z","updatedAt":"2026-08-02T12:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":{"__typename":"User","login":"me","id":"viewer"},"repository":{"nameWithOwner":"o/r"}}]}}}"#
            } else {
                XCTAssertFalse(query.contains("assignee { __typename ... on User { id login } ... on Bot { id login } ... on Team"))
                XCTAssertFalse(query.contains("requestedReviewer { __typename ... on User { id login } ... on Bot { id login } ... on Team"))
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[null,{"__typename":"AssignedEvent","id":"assigned","createdAt":"2026-08-02T12:00:00Z","assignee":{"__typename":"User","id":"reviewer","login":"alice"}},{"__typename":"PullRequestReview","id":"review","submittedAt":"2026-08-02T13:00:00Z","state":"CHANGES_REQUESTED","author":{"__typename":"User","id":"reviewer","login":"alice"}}]}}}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        let pulls = try await api.searchPullRequests(query: "is:pr author:me")
        let timeline = try await api.timeline(pullRequestID: "pr")

        XCTAssertEqual(pulls.first?.repository.nameWithOwner, "o/r")
        XCTAssertEqual(pulls.first?.author?.user?.id, "viewer")
        XCTAssertEqual(timeline.count, 2)
        guard case let .reviewed(reviewer, state) = timeline.last?.kind else {
            return XCTFail("Expected review event")
        }
        XCTAssertEqual(reviewer.login, "alice")
        XCTAssertEqual(state, .changesRequested)
    }

    func testDismissedReviewPreservesOriginalDecisionEvent() async throws {
        StubURLProtocol.handler = { request in
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            XCTAssertTrue(query.contains("REVIEW_DISMISSED_EVENT"))
            let payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequestReview","id":"review","submittedAt":"2026-08-02T13:00:00Z","state":"DISMISSED","author":{"__typename":"User","id":"reviewer","login":"alice"}},{"__typename":"ReviewDismissedEvent","id":"dismissal","createdAt":"2026-08-02T14:00:00Z","previousReviewState":"CHANGES_REQUESTED","review":{"id":"review","submittedAt":"2026-08-02T13:00:00Z","author":{"__typename":"User","id":"reviewer","login":"alice"}}}]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        let timeline = try await api.timeline(pullRequestID: "pr")

        XCTAssertEqual(timeline.count, 1)
        XCTAssertEqual(timeline.first?.id, "review")
        XCTAssertEqual(timeline.first?.at, ISO8601DateFormatter().date(from: "2026-08-02T13:00:00Z"))
        guard case let .reviewed(reviewer, state) = timeline.first?.kind else {
            return XCTFail("Expected the dismissed review's original decision")
        }
        XCTAssertEqual(reviewer.id, "reviewer")
        XCTAssertEqual(state, .changesRequested)
    }

    func testTimelineRequestsAndDecodesReopenedEvents() async throws {
        StubURLProtocol.handler = { request in
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            XCTAssertTrue(query.contains("REOPENED_EVENT"))
            XCTAssertTrue(query.contains("... on ReopenedEvent"))
            let payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"ReopenedEvent","id":"reopen","createdAt":"2026-08-02T14:00:00Z"}]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let timeline = try await api.timeline(pullRequestID: "pr")

        XCTAssertEqual(timeline.map(\.id), ["reopen"])
        guard case .reopened = timeline[0].kind else { return XCTFail("Expected reopen event") }
    }

    func testTimelinePreservesConnectionOrderAtIdenticalTimestamps() async throws {
        StubURLProtocol.handler = { request in
            let timestamp = "2026-08-02T14:00:00Z"
            let payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"ReadyForReviewEvent","id":"ready","createdAt":"\#(timestamp)"},{"__typename":"ConvertToDraftEvent","id":"draft","createdAt":"\#(timestamp)"}]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let timeline = try await api.timeline(pullRequestID: "pr")

        XCTAssertEqual(timeline.map(\.id), ["ready", "draft"])
        XCTAssertEqual(timeline.map(\.sourceOrder), [0, 1])
    }

    func testAuthoredOpenPullRequestsPaginatesWithoutSearch() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            XCTAssertTrue(query.contains("viewer"))
            XCTAssertTrue(query.contains("pullRequests"))
            XCTAssertTrue(query.contains("states: [OPEN]"))
            let variables = try XCTUnwrap(object["variables"] as? [String: Any])
            let cursor = variables["cursor"] as? String
            let id = cursor == nil ? "one" : "two"
            let hasNext = cursor == nil
            let end = hasNext ? #""next""# : "null"
            let payload = #"{"data":{"viewer":{"pullRequests":{"pageInfo":{"hasNextPage":\#(hasNext),"endCursor":\#(end)},"nodes":[{"id":"\#(id)","number":1,"title":"PR","url":"https://github.com/o/r/pull/1","createdAt":"2026-08-01T12:00:00Z","updatedAt":"2026-08-02T12:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":{"__typename":"User","login":"me","id":"viewer"},"repository":{"nameWithOwner":"o/r"}}]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))

        let pulls = try await api.authoredOpenPullRequests()

        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(Set(pulls.map(\.id)), ["one", "two"])
    }

    func testSearchRejectsRepeatedPaginationCursor() async {
        StubURLProtocol.handler = { request in
            let payload = #"{"data":{"search":{"issueCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"same"},"nodes":[]}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "not-a-real-token", session: URLSession(configuration: configuration))

        do {
            _ = try await api.searchPullRequests(query: "is:pr author:me")
            XCTFail("Expected repeated cursor to be rejected")
        } catch GitHubAPIError.invalidResponse {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testOAuthFormEncodesClientIDAndValidatesVerificationHost() async {
        StubURLProtocol.handler = { request in
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("client_id=abc%26scope%3Dwrite"))
            let payload = #"{"device_code":"device","user_code":"ABCD-EFGH","verification_uri":"https://example.com/device","expires_in":900,"interval":5}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let service = OAuthDeviceFlowService(clientID: "abc&scope=write", session: URLSession(configuration: configuration))

        do {
            _ = try await service.begin()
            XCTFail("Expected non-GitHub verification URL to be rejected")
        } catch OAuthDeviceFlowError.invalidResponse {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testActionDiscoveryUsesDirectLabelsAndNewestApplicationEvent() async throws {
        var requestNumber = 0
        StubURLProtocol.handler = { request in
            requestNumber += 1
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            XCTAssertTrue(query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("query"))
            XCTAssertFalse(query.contains("mutation"))
            let payload: String
            if requestNumber == 1 {
                payload = #"{"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequest","id":"PR_1","number":27,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/27","createdAt":"2026-08-01T00:00:00Z","updatedAt":"2026-08-11T00:00:00Z","isDraft":true,"state":"OPEN","mergedAt":null,"closedAt":null,"author":{"__typename":"User","id":"author","login":"author"},"repository":{"nameWithOwner":"Keeper-Dating/repo"}}]}}}"#
            } else if requestNumber == 2 {
                XCTAssertTrue(query.contains("query ActionPullRequests"))
                XCTAssertFalse(query.contains("timelineItems"))
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":27,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/27","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":true,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL","name":"action needed","color":"B60205"}]}}]}}"#
            } else {
                XCTAssertEqual(requestNumber, 3)
                XCTAssertTrue(query.contains("query ActionPullRequestLatestTimeline"))
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"__typename":"LabeledEvent","id":"old","createdAt":"2026-08-09T00:00:00Z","label":{"id":"LABEL","name":"action needed","color":"B60205"}},{"__typename":"UnlabeledEvent","id":"removed","createdAt":"2026-08-10T00:00:00Z","label":{"id":"LABEL","name":"action needed","color":"B60205"}},{"__typename":"LabeledEvent","id":"new","createdAt":"2026-08-11T00:00:00Z","label":{"id":"LABEL","name":"action needed","color":"B60205"}}]}}}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(configuration: actionConfiguration(), candidateIDs: [])

        guard let pull = result.pullRequests.first,
              let application = pull.applications.first else {
            XCTFail("Expected action result; requestNumber=\(requestNumber), pulls=\(result.pullRequests.count)")
            return
        }
        XCTAssertEqual(result.pullRequests.count, 1)
        XCTAssertEqual(pull.applications.map(\.labelEventID), ["new"])
        XCTAssertEqual(application.colorHex, "B60205")
        XCTAssertEqual(pull.identityVerifiedAt, ISO8601DateFormatter().date(from: "2026-08-11T00:00:00Z"))
        XCTAssertEqual(requestNumber, 3)
    }

    func testSearchHitWithoutDirectCurrentLabelDoesNotCreateAction() async throws {
        var requestNumber = 0
        StubURLProtocol.handler = { request in
            requestNumber += 1
            let payload = requestNumber == 1
                ? #"{"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequest","id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","createdAt":"2026-08-01T00:00:00Z","updatedAt":"2026-08-11T00:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":null,"repository":{"nameWithOwner":"Keeper-Dating/repo"}}]}}}"#
                : #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]},"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}]}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(configuration: actionConfiguration(), candidateIDs: [])

        XCTAssertTrue(result.pullRequests.isEmpty)
        XCTAssertEqual(result.searchDisagreementCount, 1)
    }

    func testCurrentLabelRemainsAuthoritativeWhenTimelineIsStale() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload: String
            switch requestCount {
            case 1:
                payload = #"{"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequest","id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","createdAt":"2026-08-01T00:00:00Z","updatedAt":"2026-08-11T00:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":null,"repository":{"nameWithOwner":"Keeper-Dating/repo"}}]}}}"#
            case 2:
                let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let query = try XCTUnwrap(object["query"] as? String)
                XCTAssertFalse(query.contains("timelineItems"))
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_1","name":"action needed","color":"D93F0B"}]}}]}}"#
            case 3:
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"__typename":"UnlabeledEvent","id":"STALE_REMOVE","createdAt":"2026-08-10T00:00:00Z","label":{"id":"LABEL_1","name":"action needed","color":"B60205"}}]}}}}"#
            default:
                XCTFail("Unexpected request")
                payload = #"{"data":{}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let appliedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z"))
        let known = ActionLabelApplication(
            pullRequestID: "PR_1", labelKey: "action needed", labelID: "LABEL_1",
            labelEventID: "KNOWN_APPLY", labelName: "action needed", colorHex: "B60205",
            appliedAt: appliedAt, seenAt: appliedAt, dismissedAt: nil
        )
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"],
            knownApplications: ["PR_1": ["LABEL_1": known]],
            knownPullRequestUpdatedAt: ["PR_1": appliedAt]
        )

        XCTAssertEqual(result.pullRequests.count, 1)
        XCTAssertEqual(result.pullRequests[0].applications[0].labelEventID, "KNOWN_APPLY")
        XCTAssertEqual(result.pullRequests[0].applications[0].colorHex, "D93F0B")
        XCTAssertNil(result.pullRequests[0].identityVerifiedAt)
        XCTAssertEqual(requestCount, 3)
    }

    func testNewCurrentLabelRemainsVisibleWhenTimelineLookupFails() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let status: Int
            let payload: String
            switch requestCount {
            case 1:
                status = 200
                payload = #"{"data":{"search":{"issueCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequest","id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","createdAt":"2026-08-01T00:00:00Z","updatedAt":"2026-08-11T00:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":null,"repository":{"nameWithOwner":"Keeper-Dating/repo"}}]}}}"#
            case 2:
                status = 200
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_1","name":"action needed","color":"B60205"}]}}]}}"#
            default:
                status = 500
                payload = #"{"message":"timeline replica unavailable"}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"]
        )

        let application = try XCTUnwrap(result.pullRequests.first?.applications.first)
        XCTAssertTrue(application.labelEventID.hasPrefix("current:PR_1:LABEL_1:"))
        XCTAssertTrue(application.isUnseen)
        XCTAssertNil(result.pullRequests.first?.identityVerifiedAt)
        XCTAssertEqual(requestCount, 3)
    }

    func testRemovedCurrentLabelDropsKnownApplicationWithoutTimelineLookup() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload = requestCount == 1
                ? #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
                : #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}]}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let appliedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z"))
        let known = ActionLabelApplication(
            pullRequestID: "PR_1", labelKey: "action needed", labelID: "LABEL_1",
            labelEventID: "KNOWN_APPLY", labelName: "action needed", colorHex: "B60205",
            appliedAt: appliedAt, seenAt: nil, dismissedAt: nil
        )
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"],
            knownApplications: ["PR_1": ["LABEL_1": known]],
            knownPullRequestUpdatedAt: ["PR_1": appliedAt]
        )

        XCTAssertTrue(result.pullRequests.isEmpty)
        XCTAssertEqual(requestCount, 2)
    }

    func testNewerApplicationEventCreatesNewUnseenRevision() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload: String
            switch requestCount {
            case 1:
                payload = #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
            case 2:
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_1","name":"action needed","color":"B60205"}]}}]}}"#
            default:
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"__typename":"LabeledEvent","id":"NEW_APPLY","createdAt":"2026-08-11T00:00:00Z","label":{"id":"LABEL_1","name":"action needed","color":"B60205"}}]}}}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let oldDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z"))
        let known = ActionLabelApplication(
            pullRequestID: "PR_1", labelKey: "action needed", labelID: "LABEL_1",
            labelEventID: "OLD_APPLY", labelName: "action needed", colorHex: "B60205",
            appliedAt: oldDate, seenAt: oldDate, dismissedAt: nil, deliveredAt: oldDate
        )
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"],
            knownApplications: ["PR_1": ["LABEL_1": known]],
            knownPullRequestUpdatedAt: ["PR_1": oldDate]
        )

        let application = try XCTUnwrap(result.pullRequests.first?.applications.first)
        XCTAssertEqual(application.labelEventID, "NEW_APPLY")
        XCTAssertTrue(application.isUnseen)
        XCTAssertEqual(
            result.pullRequests.first?.identityVerifiedAt,
            ISO8601DateFormatter().date(from: "2026-08-11T00:00:00Z")
        )
        XCTAssertEqual(requestCount, 3)
    }

    func testKnownCurrentLabelDoesNotRepaginateOldTransitions() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload: String
            switch requestCount {
            case 1:
                payload = #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
            case 2:
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_1","name":"action needed","color":"B60205"}]},"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":true,"startCursor":"older"},"nodes":[]}}]}}"#
            default:
                XCTFail("Known applications should avoid older transition pagination")
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let appliedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z"))
        let known = ActionLabelApplication(
            pullRequestID: "PR_1",
            labelKey: "action needed",
            labelID: "LABEL_1",
            labelEventID: "EVENT_1",
            labelName: "action needed",
            colorHex: "B60205",
            appliedAt: appliedAt,
            seenAt: nil,
            dismissedAt: nil
        )
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"],
            knownApplications: ["PR_1": ["LABEL_1": known]],
            knownPullRequestUpdatedAt: ["PR_1": try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-11T00:00:00Z"))]
        )

        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(result.pullRequests.first?.applications.first?.labelEventID, "EVENT_1")
        XCTAssertEqual(
            result.pullRequests.first?.identityVerifiedAt,
            ISO8601DateFormatter().date(from: "2026-08-11T00:00:00Z")
        )
    }

    func testRepositoryColorChangeRefreshesAnOlderKnownApplication() async throws {
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload: String
            switch requestCount {
            case 1:
                payload = #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
            case 2:
                payload = #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"Test","url":"https://github.com/Keeper-Dating/repo/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Keeper-Dating/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_1","name":"action needed","color":"D93F0B"}]},"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":true,"startCursor":"older"},"nodes":[]}}]}}"#
            case 3:
                payload = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"__typename":"LabeledEvent","id":"EVENT_1","createdAt":"2026-08-01T00:00:00Z","label":{"id":"LABEL_1","name":"action needed","color":"D93F0B"}}]}}}}"#
            default:
                XCTFail("Unexpected request after color revalidation")
                payload = #"{"data":{}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let appliedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-01T00:00:00Z"))
        let known = ActionLabelApplication(
            pullRequestID: "PR_1", labelKey: "action needed", labelID: "LABEL_1",
            labelEventID: "EVENT_1", labelName: "action needed", colorHex: "B60205",
            appliedAt: appliedAt, seenAt: appliedAt, dismissedAt: nil, deliveredAt: appliedAt
        )
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(
            configuration: actionConfiguration(),
            candidateIDs: ["PR_1"],
            knownApplications: ["PR_1": ["LABEL_1": known]],
            knownPullRequestUpdatedAt: ["PR_1": appliedAt]
        )

        XCTAssertEqual(requestCount, 3)
        XCTAssertEqual(result.pullRequests.first?.applications.first?.labelEventID, "EVENT_1")
        XCTAssertEqual(result.pullRequests.first?.applications.first?.colorHex, "D93F0B")
    }

    func testConfiguredLabelsAreDiscoveredWithOneSearchAndVerifiedDirectly() async throws {
        let labels = (1...12).map { "label \($0)" }
        let configuration = actionConfiguration(labels: labels)
        let repository = "\(configuration.organization)/repo"
        var searches: [String] = []
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            let payload: String
            if query.contains("SearchPullRequests") {
                searches.append(try XCTUnwrap(variables["query"] as? String))
                let isFirstPage = variables["cursor"] == nil
                let node = Self.searchNode(id: isFirstPage ? "PR_1" : "PR_2", repository: repository)
                payload = #"{"data":{"search":{"issueCount":2,"pageInfo":{"hasNextPage":\#(isFirstPage),"endCursor":"next"},"nodes":[\#(node)]}}}"#
            } else if query.contains("query ActionPullRequests(") {
                XCTAssertEqual(variables["ids"] as? [String], ["PR_1", "PR_2"])
                payload = #"{"data":{"nodes":[\#(Self.actionNode(id: "PR_1", label: "label 3", repository: repository)),\#(Self.actionNode(id: "PR_2", label: "label 12", repository: repository))]}}"#
            } else {
                payload = Self.emptyActionTimeline
            }
            return Self.graphQLResponse(request, payload)
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(configuration: configuration, candidateIDs: [])

        XCTAssertEqual(searches.count, 2, "One search, read over two pages")
        XCTAssertEqual(Set(searches), [try configuration.searchQuery(labels: labels)])
        XCTAssertEqual(result.pullRequests.flatMap(\.applications).map(\.labelKey).sorted(), ["label 12", "label 3"])
        XCTAssertEqual(result.searchDisagreementCount, 0)
    }

    func testCombinedLabelSearchSplitsWhenResultsAreIncomplete() async throws {
        let configuration = actionConfiguration(labels: ["one", "two", "three"])
        let repository = "\(configuration.organization)/repo"
        var searches: [String] = []
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            guard query.contains("SearchPullRequests") else {
                return Self.graphQLResponse(request, query.contains("query ActionPullRequests(")
                    ? #"{"data":{"nodes":[\#(Self.actionNode(id: "PR_1", label: "one", repository: repository))]}}"#
                    : Self.emptyActionTimeline)
            }
            let search = try XCTUnwrap(variables["query"] as? String)
            searches.append(search)
            let isCombined = search.contains(",")
            let node = Self.searchNode(id: "PR_1", repository: repository)
            return Self.graphQLResponse(request, #"{"data":{"search":{"issueCount":\#(isCombined ? 1_500 : 1),"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[\#(node)]}}}"#)
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let result = try await api.actionPullRequests(configuration: configuration, candidateIDs: [])

        XCTAssertEqual(result.pullRequests.map(\.id), ["PR_1"])
        XCTAssertEqual(searches, try [["one", "two", "three"], ["one"], ["two", "three"], ["two"], ["three"]]
            .map { try configuration.searchQuery(labels: $0) })
    }

    func testRecentTimelinesKeepResolvedPullRequestsAndReportTheRest() async throws {
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            XCTAssertTrue(query.contains("query PullRequestRecentTimelines("))
            XCTAssertEqual(variables["ids"] as? [String], ["a", "gone", "partial", "d"])
            return Self.graphQLResponse(request, #"{"data":{"nodes":[\#(Self.recentNode(eventID: "event-a")),null,\#(Self.recentNode(eventID: "event-partial")),\#(Self.recentNode(eventID: "event-d"))]},"errors":[{"type":"NOT_FOUND","path":["nodes",1],"message":"Could not resolve to a node"},{"path":["nodes",2,"timelineItems"],"message":"Something went wrong"}]}"#)
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let batch = try await api.recentTimelines(pullRequestIDs: ["a", "gone", "partial", "d"])

        XCTAssertEqual(batch.updates.map(\.id), ["a", "d"])
        XCTAssertEqual(batch.updates.flatMap(\.events).map(\.id), ["event-a", "event-d"])
        XCTAssertEqual(batch.updates.flatMap(\.events).map(\.pullRequestID), ["a", "d"])
        XCTAssertEqual(batch.error?.localizedDescription, "Could not resolve to a node")
    }

    func testRecentTimelinesFailWhenTheResponseCannotBeMatchedToTheRequest() async {
        let payloads = [
            #"{"data":{"nodes":[]}}"#,
            #"{"data":null,"errors":[{"message":"Something went wrong"}]}"#,
            #"{"data":{"nodes":[\#(Self.recentNode(eventID: "event"))]},"errors":[{"message":"No path"}]}"#
        ]
        for payload in payloads {
            StubURLProtocol.handler = { request in Self.graphQLResponse(request, payload) }
            let api = GitHubAPI(token: "test", session: stubSession())
            do {
                _ = try await api.recentTimelines(pullRequestIDs: ["a"])
                XCTFail("Expected failure for \(payload)")
            } catch is GitHubAPIError {
                // Expected.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testRecentTimelinesReportAMissingNodeWithoutAnErrorAndSkipEmptyRequests() async throws {
        var requests = 0
        StubURLProtocol.handler = { request in
            requests += 1
            return Self.graphQLResponse(request, #"{"data":{"nodes":[{}]}}"#)
        }
        let api = GitHubAPI(token: "test", session: stubSession())

        let empty = try await api.recentTimelines(pullRequestIDs: [])
        XCTAssertNil(empty.error)
        XCTAssertEqual(requests, 0)

        let batch = try await api.recentTimelines(pullRequestIDs: ["not-a-pull-request"])
        XCTAssertTrue(batch.updates.isEmpty)
        XCTAssertNotNil(batch.error)
    }

    func testPointUsageTracksGraphQLOnlyIncludingRejectedRequests() async throws {
        var used = 2_600
        StubURLProtocol.handler = { request in
            let isGraphQL = request.url?.path == "/graphql"
            let response = HTTPURLResponse(
                url: request.url!, statusCode: used == 5_000 && isGraphQL ? 403 : 200, httpVersion: nil,
                headerFields: [
                    "x-ratelimit-used": isGraphQL ? String(used) : "17",
                    "x-ratelimit-remaining": String(5_000 - used), "x-ratelimit-reset": "4000000000"
                ]
            )!
            return (response, Data((isGraphQL
                ? #"{"message":"API rate limit exceeded","data":{"viewer":{"id":"viewer","login":"me"}}}"#
                : "[]").utf8))
        }
        let api = GitHubAPI(token: "test", session: stubSession())
        let reset = Date(timeIntervalSince1970: 4_000_000_000)

        _ = try await api.viewer()
        _ = try await api.notifications(since: nil)
        let afterREST = await api.pointWindows.usages
        XCTAssertEqual(afterREST, [GitHubPointUsage(used: 2_600, resetAt: reset)])

        used = 5_000
        _ = try? await api.viewer()
        let afterRejection = await api.pointWindows.usages
        XCTAssertEqual(afterRejection, [GitHubPointUsage(used: 5_000, resetAt: reset)])
    }

    private static let emptyActionTimeline = #"{"data":{"node":{"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}}}"#

    private static func graphQLResponse(_ request: URLRequest, _ payload: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
    }

    private static func searchNode(id: String, repository: String) -> String {
        #"{"__typename":"PullRequest","id":"\#(id)","number":1,"title":"Test","url":"https://github.com/\#(repository)/pull/1","createdAt":"2026-08-01T00:00:00Z","updatedAt":"2026-08-11T00:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"author":null,"repository":{"nameWithOwner":"\#(repository)"}}"#
    }

    private static func actionNode(id: String, label: String, repository: String) -> String {
        #"{"id":"\#(id)","number":1,"title":"Test","url":"https://github.com/\#(repository)/pull/1","updatedAt":"2026-08-11T00:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"\#(repository)"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[{"id":"LABEL_\#(label)","name":"\#(label)","color":"B60205"}]}}"#
    }

    private static func recentNode(eventID: String) -> String {
        #"{"updatedAt":"2026-08-11T00:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"ReadyForReviewEvent","id":"\#(eventID)","createdAt":"2026-08-10T00:00:00Z"}]}}"#
    }

    private func actionConfiguration(labels: [String] = ["action needed"]) -> ActionNotificationConfiguration {
        ActionNotificationConfiguration(
            schemaVersion: ActionNotificationConfiguration.schemaVersion,
            organization: "Keeper-Dating",
            rules: labels.map { ActionLabelRuleConfiguration(labelName: $0) }
        )
    }

    private func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func graphQLBody(of request: URLRequest) throws -> (query: String, variables: [String: Any]) {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(buffer, count: count)
            }
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return (try XCTUnwrap(object["query"] as? String), object["variables"] as? [String: Any] ?? [:])
    }
}
