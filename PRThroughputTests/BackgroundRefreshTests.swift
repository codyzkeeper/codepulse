import Foundation
import XCTest
@testable import Codepulse

/// Runs the real model against a stubbed GitHub that reports a chosen point usage.
@MainActor
final class BackgroundRefreshTests: XCTestCase {
    private var tokenStore: KeychainTokenStore!
    private var model: AppModel?
    private let github = StubbedGitHub()

    override func setUp() {
        super.setUp()
        tokenStore = KeychainTokenStore(
            service: "app.prthroughput.PRThroughputTests.\(UUID().uuidString)",
            account: "background-refresh-test"
        )
    }

    override func tearDown() {
        model?.cancelSignIn()
        model = nil
        try? tokenStore.delete()
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testBackgroundRefreshesPauseAtFourThousandPointsWhileManualRefreshStillWorks() async throws {
        let model = try await connectedModel(used: 100)
        XCTAssertEqual(model.refreshPace, .normal)

        github.used = 4_000
        await model.refreshNow()
        XCTAssertEqual(model.refreshPace, .paused(until: github.reset))
        XCTAssertEqual(model.syncHealth, .paused(until: github.reset))
        XCTAssertNil(model.errorMessage)

        let whenPaused = github.requests
        await model.runScheduledRefresh()
        await model.runScheduledActionRefresh()
        XCTAssertEqual(github.requests, whenPaused, "A paused background pass must not contact GitHub.")

        let syncedAt = try XCTUnwrap(model.snapshot?.metadata.lastSuccessfulSync)
        await model.refreshNow()
        XCTAssertGreaterThan(github.requests, whenPaused)
        XCTAssertGreaterThan(try XCTUnwrap(model.snapshot?.metadata.lastSuccessfulSync), syncedAt)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.refreshPace, .paused(until: github.reset))
    }

    func testBackgroundRefreshesResumeAfterTheReset() async throws {
        let model = try await connectedModel(used: 100)
        github.used = 4_200
        github.reset = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 2).rounded(.up))
        await model.refreshNow()
        XCTAssertTrue(model.refreshPace.isPaused)

        try await Task.sleep(for: .seconds(max(0, github.reset.timeIntervalSinceNow) + 0.1))
        github.used = 3
        await model.runScheduledRefresh()

        XCTAssertEqual(model.refreshPace, .normal)
    }

    func testUsageAboveTwentyFiveHundredSlowsBackgroundRefreshes() async throws {
        let model = try await connectedModel(used: 2_500)
        XCTAssertEqual(model.refreshPace, .slowed)
        XCTAssertEqual(model.syncHealth, .slowed)

        let requests = github.requests
        await model.runScheduledRefresh()
        await model.runScheduledActionRefresh()
        XCTAssertEqual(github.requests, requests, "A slowed pass right after a refresh is not due yet.")
    }

    func testManualRefreshReportsAnErrorOnceGitHubHasNoPointsLeft() async throws {
        let model = try await connectedModel(used: 100)
        github.used = 5_000
        github.isExhausted = true

        await model.refreshNow()

        XCTAssertTrue(model.refreshPace.isPaused)
        XCTAssertNotNil(model.errorMessage, "A refresh the user asked for must say why it did nothing.")
        await model.runScheduledRefresh()
        XCTAssertNotNil(model.errorMessage)
    }

    private func connectedModel(used: Int) async throws -> AppModel {
        try tokenStore.save("saved-token")
        github.used = used
        let github = github
        StubURLProtocol.handler = { @Sendable request in try github.respond(to: request) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let model = AppModel(
            snapshotStore: try? SnapshotStore(inMemory: true),
            actionConfiguration: .blank,
            metricExclusions: MetricRepositoryExclusions(repositories: []),
            tokenStore: tokenStore,
            makeAPI: { GitHubAPI(token: $0, session: session, retryBaseDelay: 0) },
            sessionTiming: SessionTiming(
                reconnectDelays: [.zero], rejectionGracePeriod: .seconds(120), rejectionsToConfirm: 3
            )
        )
        self.model = model
        await model.restoreSession()
        XCTAssertEqual(model.connectionState, .connected)
        XCTAssertNotNil(model.snapshot)
        return model
    }
}

/// An account with no pull requests.
private final class StubbedGitHub: @unchecked Sendable {
    private let lock = NSLock()
    private var state = (used: 0, reset: Date(timeIntervalSince1970: 4_000_000_000), isExhausted: false, requests: 0)

    var used: Int {
        get { lock.withLock { state.used } }
        set { lock.withLock { state.used = newValue } }
    }
    var reset: Date {
        get { lock.withLock { state.reset } }
        set { lock.withLock { state.reset = newValue } }
    }
    var isExhausted: Bool {
        get { lock.withLock { state.isExhausted } }
        set { lock.withLock { state.isExhausted = newValue } }
    }
    /// GraphQL requests only; the label catalog uses REST.
    var requests: Int { lock.withLock { state.requests } }

    func respond(to request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = try XCTUnwrap(request.url)
        guard url.path == "/graphql" else {
            return (HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["x-ratelimit-used": "4999", "x-ratelimit-reset": "4000000000"]
            )!, Data("[]".utf8))
        }
        let current = lock.withLock {
            state.requests += 1
            return state
        }
        let headers = [
            "x-ratelimit-limit": current.isExhausted ? "5000" : "10000",
            "x-ratelimit-remaining": current.isExhausted ? "0" : String(10_000 - current.used),
            "x-ratelimit-used": String(current.used),
            "x-ratelimit-reset": String(Int(current.reset.timeIntervalSince1970))
        ]
        let query = try StubURLProtocol.graphQLBody(of: request).query
        let payload = if current.isExhausted {
            #"{"errors":[{"type":"RATE_LIMIT","message":"API rate limit already exceeded"}]}"#
        } else if query.contains("SearchPullRequests") {
            #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
        } else if query.contains("ViewerOpenPullRequests") {
            #"{"data":{"viewer":{"pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}"#
        } else {
            #"{"data":{"viewer":{"id":"viewer-id","login":"octocat"}}}"#
        }
        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data(payload.utf8))
    }
}
