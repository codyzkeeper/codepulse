import XCTest
@testable import Codepulse

final class SyncCoordinatorTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testOnlyUnauthorizedFailuresInvalidateTheSession() {
        XCTAssertTrue(AppModel.shouldDisconnect(after: GitHubAPIError.unauthorized))
        XCTAssertFalse(AppModel.shouldDisconnect(after: GitHubAPIError.rateLimited(resetAt: nil)))
        XCTAssertFalse(AppModel.shouldDisconnect(after: URLError(.notConnectedToInternet)))
    }

    func testSyncHealthSurfacesActionFailureOverVerifiedSnapshot() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = AppModel.resolveSyncHealth(
            dataVerified: true,
            fullSyncDate: now,
            actionSyncDate: now,
            actionConfigured: true,
            actionError: "GitHub returned an unreadable response.",
            syncError: nil,
            now: now
        )

        XCTAssertEqual(health, .actionError)
    }

    func testSyncHealthSurfacesStaleConfiguredActionLane() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = AppModel.resolveSyncHealth(
            dataVerified: true,
            fullSyncDate: now,
            actionSyncDate: now.addingTimeInterval(-181),
            actionConfigured: true,
            actionError: nil,
            syncError: nil,
            now: now
        )

        XCTAssertEqual(health, .stale)
    }

    func testSyncHealthIsReconciledOnlyWhenEveryConfiguredLaneIsFresh() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = AppModel.resolveSyncHealth(
            dataVerified: true,
            fullSyncDate: now.addingTimeInterval(-900),
            actionSyncDate: now.addingTimeInterval(-60),
            actionConfigured: true,
            actionError: nil,
            syncError: nil,
            now: now
        )

        XCTAssertEqual(health, .reconciled)
    }

    func testTimelineCacheRequiresCurrentSchemaAndUnchangedPullRequest() {
        let updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(SyncCoordinator.canReuseTimeline(
            schemaVersion: nil,
            cachedUpdatedAt: updatedAt,
            currentUpdatedAt: updatedAt
        ))
        XCTAssertFalse(SyncCoordinator.canReuseTimeline(
            schemaVersion: TimelineEvent.sourceSchemaVersion,
            cachedUpdatedAt: updatedAt.addingTimeInterval(-1),
            currentUpdatedAt: updatedAt
        ))
        XCTAssertTrue(SyncCoordinator.canReuseTimeline(
            schemaVersion: TimelineEvent.sourceSchemaVersion,
            cachedUpdatedAt: updatedAt,
            currentUpdatedAt: updatedAt
        ))
    }

    func testRecentTimelineSuffixRebasesAgainstCachedSourceOrder() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let previous = [
            TimelineEvent(id: "old", pullRequestID: "pr", kind: .readyForReview,
                          at: now.addingTimeInterval(-1), sourceOrder: 98),
            TimelineEvent(id: "overlap", pullRequestID: "pr", kind: .reopened,
                          at: now, sourceOrder: 99)
        ]
        let update = RecentPullRequestUpdate(
            id: "pr", updatedAt: now, isDraft: true, state: "OPEN", mergedAt: nil, closedAt: nil,
            events: [
                TimelineEvent(id: "overlap", pullRequestID: "pr", kind: .reopened,
                              at: now, sourceOrder: 0),
                TimelineEvent(id: "new", pullRequestID: "pr", kind: .convertedToDraft,
                              at: now, sourceOrder: 1)
            ]
        )

        let merged = SyncCoordinator.mergingTimelineUpdates(previous: previous, updates: [update])

        XCTAssertEqual(merged.map(\.id), ["old", "overlap", "new"])
        XCTAssertEqual(merged.map(\.sourceOrder), [98, 99, 100])
    }

    func testTimelineNotificationDeltaExcludesKnownAndStaleEvents() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let viewer = GitHubUser(id: "viewer", login: "me", kind: .user)
        let known = TimelineEvent(id: "known", pullRequestID: "pr", kind: .merged, at: now)
        let stale = TimelineEvent(id: "stale", pullRequestID: "pr", kind: .merged, at: now.addingTimeInterval(-3_600))
        let recent = TimelineEvent(id: "recent", pullRequestID: "pr", kind: .merged, at: now.addingTimeInterval(-60))
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastSuccessfulSync = now
        let previous = AppSnapshot(
            viewer: viewer,
            pullRequests: [],
            events: [known],
            handoffs: [],
            assignedPullRequestIDs: [],
            attentionItems: [],
            metadata: metadata
        )

        let delta = SyncCoordinator.timelineNotificationDelta(
            events: [known, stale, recent],
            previous: previous
        )

        XCTAssertEqual(delta.map(\.id), ["recent"])
    }

    func testAssignmentRefreshDoesNotAdvanceFullSyncFreshness() async throws {
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = Data(#"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#.utf8)
            return (response, body)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        let viewer = GitHubUser(id: "viewer", login: "me", kind: .user)
        let fullSyncAt = Date(timeIntervalSince1970: 1_700_000_000)
        var metadata = SyncMetadata.empty
        metadata.lastSuccessfulSync = fullSyncAt
        let previous = AppSnapshot(
            viewer: viewer,
            pullRequests: [],
            events: [],
            handoffs: [],
            assignedPullRequestIDs: ["old"],
            attentionItems: [],
            metadata: metadata
        )

        let result = try await coordinator.refreshAssigned(previous: previous, configuration: .blank)

        XCTAssertEqual(result.snapshot.metadata.lastSuccessfulSync, fullSyncAt)
        XCTAssertTrue(result.snapshot.assignedPullRequestIDs.isEmpty)
    }

    func testAssignmentRemovalImmediatelyCreatesAndContinuesWatchingHandoff() async throws {
        let now = Date(timeIntervalSince1970: 1_786_032_000)
        let formatter = ISO8601DateFormatter()
        let unassignedAt = formatter.string(from: now.addingTimeInterval(-30))
        let assignedAt = formatter.string(from: now.addingTimeInterval(-20))
        let requestedAt = formatter.string(from: now.addingTimeInterval(-10))
        let reviewedAt = formatter.string(from: now.addingTimeInterval(5))
        var includeDecision = false
        var timelineRequestCount = 0
        StubURLProtocol.handler = { request in
            let body = try XCTUnwrap(request.httpBody ?? Self.readBodyStream(request.httpBodyStream))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let query = try XCTUnwrap(object["query"] as? String)
            let payload: String
            if query.contains("SearchPullRequests") {
                payload = #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
            } else {
                XCTAssertTrue(query.contains("PullRequestRecentTimelines"))
                timelineRequestCount += 1
                let review = includeDecision
                    ? #",{"__typename":"PullRequestReview","id":"review","submittedAt":"\#(reviewedAt)","state":"CHANGES_REQUESTED","author":{"__typename":"User","id":"reviewer","login":"alice"}}"#
                    : ""
                payload = #"{"data":{"nodes":[{"updatedAt":"\#(requestedAt)","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"UnassignedEvent","id":"unassigned","createdAt":"\#(unassignedAt)","assignee":{"__typename":"User","id":"viewer","login":"me"}},{"__typename":"AssignedEvent","id":"assigned","createdAt":"\#(assignedAt)","assignee":{"__typename":"User","id":"reviewer","login":"alice"}},{"__typename":"ReviewRequestedEvent","id":"requested","createdAt":"\#(requestedAt)","requestedReviewer":{"__typename":"User","id":"reviewer","login":"alice"}}\#(review)]}}]}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        let viewer = GitHubUser(id: "viewer", login: "me", kind: .user)
        let pull = PullRequestSnapshot(
            id: "pr", repository: "o/r", number: 7, title: "Ship it",
            url: URL(string: "https://github.com/o/r/pull/7")!, authorID: viewer.id,
            eligibleAt: now.addingTimeInterval(-3_600), updatedAt: now,
            isDraft: false, state: .open
        )
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastSuccessfulSync = now.addingTimeInterval(-60)
        let previous = AppSnapshot(
            viewer: viewer, pullRequests: [pull], events: [], handoffs: [],
            assignedPullRequestIDs: [pull.id], attentionItems: [], metadata: metadata
        )

        let handedOff = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)

        XCTAssertTrue(handedOff.snapshot.assignedPullRequestIDs.isEmpty)
        XCTAssertEqual(handedOff.snapshot.handoffs.count, 1)
        guard case .pending = handedOff.snapshot.handoffs[0].outcome else {
            return XCTFail("Expected the new handoff to be pending")
        }

        includeDecision = true
        // The initial handoff watch has expired here. The pending-review cadence
        // still finds the decision and must start a fresh post-decision watch.
        let decided = try await coordinator.refreshAssigned(
            previous: handedOff.snapshot,
            now: now.addingTimeInterval(430),
            configuration: .blank
        )

        guard case .changesRequested = decided.snapshot.handoffs[0].outcome else {
            return XCTFail("Expected the watched handoff to pick up the review decision")
        }
        XCTAssertTrue(decided.snapshot.attentionItems.isEmpty, "Review decisions are metrics, not direct-tag inbox items")

        _ = try await coordinator.refreshAssigned(
            previous: decided.snapshot,
            now: now.addingTimeInterval(490),
            configuration: .blank
        )
        XCTAssertEqual(timelineRequestCount, 3, "A decided PR should remain on the targeted watch for a prompt merge update")
    }

    func testPendingReviewsAreReadInBatchesOfTwentyOnEveryOtherPass() async throws {
        let ids = (0..<48).map { String(format: "pr-%02d", $0) }
        var batches: [[String]] = []
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            guard query.contains("PullRequestRecentTimelines") else { return Self.emptySearch(request) }
            let requested = try XCTUnwrap(variables["ids"] as? [String])
            batches.append(requested)
            return Self.response(request, #"{"data":{"nodes":[\#(requested.map { Self.approvedNode($0) }.joined(separator: ","))]}}"#)
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: Self.stubSession()))
        let previous = pendingSnapshot(ids: ids)

        _ = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)
        XCTAssertTrue(batches.isEmpty)
        let result = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)

        XCTAssertEqual(batches.map(\.count), [20, 20, 8])
        XCTAssertEqual(batches.flatMap { $0 }, ids)
        XCTAssertNil(result.snapshot.metadata.lastError)
        XCTAssertEqual(result.snapshot.handoffs.count, 48)
        for handoff in result.snapshot.handoffs {
            guard case let .approved(_, reviewID) = handoff.outcome else { return XCTFail("Expected an approval") }
            XCTAssertEqual(reviewID, "review-\(handoff.pullRequestID)", "Each result must land on its own pull request")
        }
    }

    func testAnUnreadablePullRequestDoesNotHoldBackOtherPendingReviews() async throws {
        let ids = (0..<25).map { String(format: "pr-%02d", $0) }
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            guard query.contains("PullRequestRecentTimelines") else { return Self.emptySearch(request) }
            let requested = try XCTUnwrap(variables["ids"] as? [String])
            let nodes = requested.map { $0 == "pr-00" ? "null" : Self.approvedNode($0) }.joined(separator: ",")
            let errors = requested.contains("pr-00")
                ? #","errors":[{"path":["nodes",0],"message":"Could not resolve to a node"}]"# : ""
            return Self.response(request, #"{"data":{"nodes":[\#(nodes)]}\#(errors)}"#)
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: Self.stubSession()))
        let previous = pendingSnapshot(ids: ids)

        _ = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)
        let result = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)

        XCTAssertEqual(result.snapshot.handoffs.filter { $0.outcome == .pending }.map(\.pullRequestID), ["pr-00"])
        XCTAssertEqual(result.snapshot.metadata.lastError, "Could not resolve to a node")
    }

    func testAFailedBatchStopsFurtherRequestsAndKeepsEarlierResults() async throws {
        let ids = (0..<60).map { String(format: "pr-%02d", $0) }
        var batches = 0
        StubURLProtocol.handler = { request in
            let (query, variables) = try StubURLProtocol.graphQLBody(of: request)
            guard query.contains("PullRequestRecentTimelines") else { return Self.emptySearch(request) }
            batches += 1
            guard batches == 1 else { return Self.response(request, #"{"message":"timeout"}"#, status: 502) }
            let requested = try XCTUnwrap(variables["ids"] as? [String])
            return Self.response(request, #"{"data":{"nodes":[\#(requested.map { Self.approvedNode($0) }.joined(separator: ","))]}}"#)
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: Self.stubSession()))
        let previous = pendingSnapshot(ids: ids)

        _ = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)
        let result = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: .blank)

        XCTAssertEqual(batches, 2)
        XCTAssertEqual(result.snapshot.handoffs.filter { $0.outcome != .pending }.count, 20)
        XCTAssertNotNil(result.snapshot.metadata.lastError)
    }

    /// The reviewer can be assigned up to five minutes after the viewer steps
    /// away, and GitHub can publish the events late. One-minute passes that each
    /// take a few seconds must still see it.
    func testHandoffWatchOutlastsTheMatchingWindowAtOneMinutePasses() async throws {
        var watched: [TimeInterval] = []
        var elapsed: TimeInterval = 0
        StubURLProtocol.handler = { request in
            let (query, _) = try StubURLProtocol.graphQLBody(of: request)
            guard query.contains("PullRequestRecentTimelines") else { return Self.emptySearch(request) }
            watched.append(elapsed)
            return Self.response(request, #"{"data":{"nodes":[{"updatedAt":"2027-01-15T08:00:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}]}}"#)
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: Self.stubSession()))
        var snapshot = pendingSnapshot(ids: ["pr"])
        snapshot.events = []
        snapshot.handoffs = []
        snapshot.assignedPullRequestIDs = ["pr"]

        while elapsed < 600 {
            snapshot = try await coordinator.refreshAssigned(
                previous: snapshot, now: now.addingTimeInterval(elapsed), configuration: .blank
            ).snapshot
            elapsed += RefreshSchedule.passInterval + 5
        }

        XCTAssertEqual(watched.first, 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(watched.last), HandoffMatcher.matchingWindow + RefreshSchedule.passInterval)
        XCTAssertLessThan(try XCTUnwrap(watched.last), 480, "The watch must end")
    }

    func testTimelineNotificationDeltaIsEmptyBeforeBaseline() {
        let viewer = GitHubUser(id: "viewer", login: "me", kind: .user)
        let event = TimelineEvent(id: "event", pullRequestID: "pr", kind: .merged, at: Date())
        let previous = AppSnapshot(
            viewer: viewer,
            pullRequests: [],
            events: [],
            handoffs: [],
            assignedPullRequestIDs: [],
            attentionItems: [],
            metadata: .empty
        )

        XCTAssertTrue(SyncCoordinator.timelineNotificationDelta(events: [event], previous: previous).isEmpty)
    }

    func testAttentionNormalizationKeepsNewestVerifiedMentionRevisionPerThread() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = URL(string: "https://github.com/o/r/pull/7")!
        let oldMention = AttentionItem(
            id: "thread:7", kind: .mention, level: .loud,
            title: "Old title", repository: "o/r", url: url,
            createdAt: now.addingTimeInterval(-120), revisionID: "comment:1:1",
            verificationVersion: AttentionItem.directMentionVerificationVersion,
            seenRevisionID: "comment:1:1"
        )
        let latestMention = AttentionItem(
            id: "thread:7", kind: .mention, level: .loud,
            title: "Current title", repository: "o/r", url: url,
            createdAt: now.addingTimeInterval(-60), revisionID: "comment:2:1",
            verificationVersion: AttentionItem.directMentionVerificationVersion,
            seenRevisionID: "comment:1:1"
        )
        let legacyAssignment = AttentionItem(
            id: "legacy", kind: .assigned, level: .persistent,
            title: "Current title", repository: "o/r", url: url, createdAt: now
        )

        let normalized = SyncCoordinator.normalizeAttention(
            [oldMention, latestMention, legacyAssignment],
            now: now
        )

        XCTAssertEqual(normalized.map(\.id), ["thread:7"])
        XCTAssertEqual(normalized[0].revisionID, "comment:2:1")
        XCTAssertEqual(normalized[0].seenRevisionID, "comment:1:1")
        XCTAssertTrue(normalized[0].isUnseen)
    }

    func testAttentionNormalizationDoesNotResurrectAcknowledgedRevision() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let url = URL(string: "https://github.com/o/r/pull/7")!
        let acknowledged = AttentionItem(
            id: "thread:7", kind: .mention, level: .loud,
            title: "Mention", repository: "o/r", url: url,
            createdAt: now, revisionID: "comment:2:1",
            verificationVersion: AttentionItem.directMentionVerificationVersion,
            seenRevisionID: "comment:2:1", acknowledgedRevisionID: "comment:2:1"
        )

        let normalized = SyncCoordinator.normalizeAttention([acknowledged], now: now)

        XCTAssertEqual(normalized.count, 1)
        XCTAssertFalse(normalized[0].isActive)
        XCTAssertFalse(normalized[0].isUnseen)
    }

    func testAttentionNormalizationExpiresActiveItemsOutsideBackfillWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expired = AttentionItem(
            id: "thread:7", kind: .mention, level: .loud,
            title: "Expired", repository: "o/r",
            url: URL(string: "https://github.com/o/r/pull/7")!,
            createdAt: now.addingTimeInterval(-31 * 24 * 3_600),
            revisionID: "issueComment:1:1",
            verificationVersion: AttentionItem.directMentionVerificationVersion
        )

        XCTAssertTrue(SyncCoordinator.normalizeAttention([expired], now: now).isEmpty)
    }

    func testDirectMentionMatcherRejectsQuotedCodeAndUsernamePrefixes() {
        XCTAssertTrue(DirectMentionMatcher.containsDirectMention(in: "Please decide, @OctoCat.", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "`@octocat`", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "> @octocat said this", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "@octocat-old", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "```\n@octocat\n```", login: "octocat"))
        XCTAssertTrue(DirectMentionMatcher.containsDirectMention(in: "```ignored```\n@octocat", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "``@octocat with ` inside``", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "<code>@octocat</code>", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "<pre>\n@octocat\n</pre>", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "<!-- @octocat -->", login: "octocat"))
        XCTAssertFalse(DirectMentionMatcher.containsDirectMention(in: "- > @octocat quoted", login: "octocat"))
        XCTAssertTrue(DirectMentionMatcher.containsDirectMention(in: "``ignored`` and @octocat", login: "octocat"))
    }

    func testNotificationPollCreatesOnlyUnreadVerifiedDirectMention() async throws {
        let recent = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            let payload: String
            switch path {
            case "/notifications":
                payload = #"[{"id":"27","unread":true,"reason":"mention","updated_at":"\#(recent)","subject":{"title":"Needs a decision","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/o/r/issues/comments/99","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}},{"id":"28","unread":true,"reason":"assign","updated_at":"\#(recent)","subject":{"title":"Assigned only","url":"https://api.github.com/repos/o/r/pulls/28","latest_comment_url":null,"type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}},{"id":"29","unread":false,"reason":"mention","updated_at":"\#(recent)","subject":{"title":"Already read","url":"https://api.github.com/repos/o/r/pulls/29","latest_comment_url":null,"type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}]"#
            case "/repos/o/r/issues/comments/99":
                payload = #"{"id":99,"body":"@me please decide","user":{"login":"alice"},"created_at":"\#(recent)","updated_at":"\#(recent)","submitted_at":null}"#
            default:
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastNotificationSync = Date(timeIntervalSince1970: 1_786_000_000)
        let previous = AppSnapshot(
            viewer: GitHubUser(id: "viewer", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: [], metadata: metadata
        )

        let (updated, newItems) = try await coordinator.pollNotifications(previous: previous)

        XCTAssertEqual(updated.attentionItems.map(\.id), ["thread:27"])
        XCTAssertEqual(newItems.map(\.id), ["thread:27"])
        guard let item = updated.attentionItems.first else {
            return XCTFail("Expected verified mention; error=\(updated.metadata.lastError as Any)")
        }
        XCTAssertTrue(item.isUnseen)
        XCTAssertTrue(item.revisionID?.hasPrefix("issueComment:99:") == true)
    }

    func testNotificationPollDoesNotUseUnrelatedCommentToVerifyLatestSource() async throws {
        var requestedPaths: [String] = []
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            requestedPaths.append(path)
            let payload: String
            switch path {
            case "/notifications":
                payload = #"[{"id":"27","unread":true,"reason":"mention","updated_at":"2026-08-06T18:00:00Z","subject":{"title":"No current tag","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/o/r/issues/comments/99","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}]"#
            case "/repos/o/r/issues/comments/99":
                payload = #"{"id":99,"body":"No direct tag here","user":{"login":"alice"},"created_at":"2026-08-06T18:00:00Z","updated_at":"2026-08-06T18:00:00Z","submitted_at":null}"#
            case "/repos/o/r/issues/27/comments":
                payload = #"[{"id":98,"body":"@me this older comment must not qualify","user":{"login":"bob"},"created_at":"2026-08-06T17:59:00Z","updated_at":"2026-08-06T17:59:00Z","submitted_at":null}]"#
            default:
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastNotificationSync = Date(timeIntervalSince1970: 1_786_000_000)
        let previous = AppSnapshot(
            viewer: GitHubUser(id: "viewer", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: [], metadata: metadata
        )

        let (updated, newItems) = try await coordinator.pollNotifications(previous: previous)

        XCTAssertTrue(updated.attentionItems.isEmpty)
        XCTAssertTrue(newItems.isEmpty)
        XCTAssertEqual(requestedPaths, ["/notifications", "/repos/o/r/issues/comments/99"])
    }

    func testNotificationPollRemovesActiveItemWhenGitHubThreadIsRead() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/notifications")
            let payload = #"[{"id":"27","unread":false,"reason":"mention","updated_at":"2026-08-06T18:00:00Z","subject":{"title":"Handled elsewhere","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/o/r/issues/comments/99","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}]"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastNotificationSync = Date(timeIntervalSince1970: 1_786_000_000)
        let existing = AttentionItem(
            id: "thread:27", kind: .mention, level: .loud,
            title: "Handled elsewhere", repository: "o/r",
            url: URL(string: "https://github.com/o/r/pull/27")!,
            createdAt: Date(), revisionID: "issueComment:99:1",
            verificationVersion: AttentionItem.directMentionVerificationVersion
        )
        let previous = AppSnapshot(
            viewer: GitHubUser(id: "viewer", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: [existing], metadata: metadata
        )

        let (updated, newItems) = try await coordinator.pollNotifications(previous: previous)

        XCTAssertTrue(updated.attentionItems.isEmpty)
        XCTAssertTrue(newItems.isEmpty)
    }

    func testNotificationVerificationFailureDoesNotAdvanceCursor() async throws {
        let recent = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let cursor = Date(timeIntervalSince1970: 1_786_000_000)
        StubURLProtocol.handler = { request in
            if request.url?.path == "/notifications" {
                let payload = #"[{"id":"27","unread":true,"reason":"mention","updated_at":"\#(recent)","subject":{"title":"Cannot verify","url":"https://api.github.com/repos/o/r/pulls/27","latest_comment_url":"https://api.github.com/repos/o/r/issues/comments/99","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}},{"id":"28","unread":true,"reason":"mention","updated_at":"\#(recent)","subject":{"title":"Can verify","url":"https://api.github.com/repos/o/r/pulls/28","latest_comment_url":"https://api.github.com/repos/o/r/comments/100","type":"PullRequest"},"repository":{"full_name":"o/r","html_url":"https://github.com/o/r"}}]"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            if request.url?.path == "/repos/o/r/comments/100" {
                let payload = #"{"id":100,"body":"@me decide","user":{"login":"alice"},"created_at":"\#(recent)","updated_at":"\#(recent)","submitted_at":null}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
            }
            let payload = #"{"message":"temporary failure"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = GitHubAPI(token: "test", session: URLSession(configuration: configuration))
        let coordinator = SyncCoordinator(api: api)
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastNotificationSync = cursor
        let previous = AppSnapshot(
            viewer: GitHubUser(id: "viewer", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: [], metadata: metadata
        )

        let (updated, newItems) = try await coordinator.pollNotifications(previous: previous)

        XCTAssertEqual(updated.metadata.lastNotificationSync, cursor)
        XCTAssertNotNil(updated.metadata.lastError)
        XCTAssertEqual(updated.attentionItems.map(\.id), ["thread:28"])
        XCTAssertEqual(newItems.map(\.id), ["thread:28"])
    }

    func testEligibilityUsesFirstNonDraftMoment() {
        let createdAt = Date(timeIntervalSince1970: 1_000)
        let converted = TimelineEvent(id: "draft", pullRequestID: "pr", kind: .convertedToDraft, at: createdAt.addingTimeInterval(60))
        let ready = TimelineEvent(id: "ready", pullRequestID: "pr", kind: .readyForReview, at: createdAt.addingTimeInterval(120))

        XCTAssertEqual(
            SyncCoordinator.eligibleAt(createdAt: createdAt, currentIsDraft: false, events: [converted, ready]),
            createdAt
        )
        XCTAssertEqual(
            SyncCoordinator.eligibleAt(createdAt: createdAt, currentIsDraft: false, events: [ready]),
            ready.at
        )
        XCTAssertNil(SyncCoordinator.eligibleAt(createdAt: createdAt, currentIsDraft: true, events: []))

        let tiedReady = TimelineEvent(id: "tied-ready", pullRequestID: "pr", kind: .readyForReview, at: ready.at)
        let tiedDraft = TimelineEvent(id: "tied-draft", pullRequestID: "pr", kind: .convertedToDraft, at: ready.at)
        XCTAssertEqual(
            SyncCoordinator.eligibleAt(createdAt: createdAt, currentIsDraft: false, events: [tiedReady, tiedDraft]),
            createdAt
        )
        XCTAssertEqual(
            SyncCoordinator.eligibleAt(createdAt: createdAt, currentIsDraft: true, events: [tiedDraft, tiedReady]),
            ready.at
        )
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Each pull request was handed to a reviewer ten minutes ago and is undecided.
    private func pendingSnapshot(ids: [String]) -> AppSnapshot {
        let viewer = GitHubUser(id: "viewer", login: "me", kind: .user)
        let reviewer = GitHubUser(id: "reviewer", login: "alice", kind: .user)
        let events = SyncCoordinator.sortedTimelineEvents(ids.flatMap { id in
            [TimelineEventKind.unassigned(viewer), .assigned(reviewer), .reviewRequested(reviewer)].enumerated().map {
                TimelineEvent(
                    id: "\(id)-\($0.offset)", pullRequestID: id, kind: $0.element,
                    at: now.addingTimeInterval(-600), sourceOrder: $0.offset
                )
            }
        })
        var metadata = SyncMetadata.empty
        metadata.baselineEstablished = true
        metadata.lastSuccessfulSync = now.addingTimeInterval(-60)
        return AppSnapshot(
            viewer: viewer,
            pullRequests: ids.enumerated().map { index, id in
                PullRequestSnapshot(
                    id: id, repository: "o/r", number: index + 1, title: id,
                    url: URL(string: "https://github.com/o/r/pull/\(index + 1)")!, authorID: viewer.id,
                    eligibleAt: now.addingTimeInterval(-3_600), updatedAt: now.addingTimeInterval(-600),
                    isDraft: false, state: .open
                )
            },
            events: events,
            handoffs: HandoffResolver.resolve(
                handoffs: HandoffMatcher.match(events: events, viewerID: viewer.id), events: events
            ),
            assignedPullRequestIDs: [], attentionItems: [], metadata: metadata
        )
    }

    private static func approvedNode(_ id: String) -> String {
        #"{"updatedAt":"2027-01-15T07:59:00Z","isDraft":false,"state":"OPEN","mergedAt":null,"closedAt":null,"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"PullRequestReview","id":"review-\#(id)","submittedAt":"2027-01-15T07:59:00Z","state":"APPROVED","author":{"__typename":"User","id":"reviewer","login":"alice"}}]}}"#
    }

    private static func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func emptySearch(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        response(request, #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#)
    }

    private static func response(
        _ request: URLRequest, _ payload: String, status: Int = 200
    ) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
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
}
