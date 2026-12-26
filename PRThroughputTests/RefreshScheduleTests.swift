import Foundation
import XCTest
@testable import Codepulse

final class RefreshScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var reset: Date { now.addingTimeInterval(1_800) }

    func testPaceFollowsPointsUsedRatherThanPointsRemaining() {
        func pace(_ used: Int) -> RefreshPace {
            .resolve(usages: [GitHubPointUsage(used: used, resetAt: reset)], now: now)
        }
        XCTAssertEqual(pace(0), .normal)
        XCTAssertEqual(pace(2_499), .normal)
        XCTAssertEqual(pace(2_500), .slowed)
        XCTAssertEqual(pace(3_999), .slowed)
        XCTAssertEqual(pace(4_000), .paused(until: reset))
        XCTAssertEqual(pace(9_000), .paused(until: reset))
    }

    func testPaceReturnsToNormalAtTheResetAndNeverPausesWithoutOne() {
        let usage = GitHubPointUsage(used: 4_500, resetAt: reset)
        XCTAssertEqual(RefreshPace.resolve(usages: [usage], now: reset.addingTimeInterval(-1)), .paused(until: reset))
        XCTAssertEqual(RefreshPace.resolve(usages: [usage], now: reset), .normal)
        XCTAssertEqual(RefreshPace.resolve(usages: [], now: now), .normal)
        XCTAssertEqual(
            RefreshPace.resolve(usages: [GitHubPointUsage(used: 4_500, resetAt: nil)], now: now), .slowed,
            "A pause with no known end would never lift."
        )
    }

    func testPaceFollowsTheFullestWindowWhenGitHubAlternatesBetweenTwo() {
        let laterReset = reset.addingTimeInterval(900)
        var windows = GitHubPointWindows()
        func pace(at date: Date) -> RefreshPace { .resolve(usages: windows.usages, now: date) }

        windows.record(GitHubPointUsage(used: 4_100, resetAt: reset), now: now)
        windows.record(GitHubPointUsage(used: 30, resetAt: laterReset), now: now)
        XCTAssertEqual(pace(at: now), .paused(until: reset), "A quieter window must not lift the pause")
        XCTAssertEqual(pace(at: reset), .normal)

        windows.record(GitHubPointUsage(used: 4_000, resetAt: laterReset), now: now)
        XCTAssertEqual(pace(at: now), .paused(until: laterReset))

        windows.record(GitHubPointUsage(used: 3_990, resetAt: laterReset), now: now)
        XCTAssertEqual(windows.usages.map(\.used), [4_100, 4_000], "A late response must not lower the count")

        let next = GitHubPointUsage(used: 1, resetAt: laterReset.addingTimeInterval(3_600))
        windows.record(next, now: laterReset)
        XCTAssertEqual(windows.usages, [next], "Windows that have reset are dropped")
    }

    func testUsageComesFromTheUsedHeaderOrIsDerivedFromTheLimit() {
        XCTAssertEqual(
            usage(["x-ratelimit-used": "4100", "x-ratelimit-limit": "10000", "x-ratelimit-remaining": "5900",
                   "x-ratelimit-reset": "1800001800"]),
            GitHubPointUsage(used: 4_100, resetAt: reset)
        )
        XCTAssertEqual(usage(["x-ratelimit-limit": "10000", "x-ratelimit-remaining": "7000"])?.used, 3_000)
        XCTAssertEqual(
            usage(["x-ratelimit-used": "oops", "x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0"])?.used, 5_000
        )
        XCTAssertNil(usage(["x-ratelimit-remaining": "4000"]))
        XCTAssertNil(usage(["x-ratelimit-used": "-5"]))
        XCTAssertNil(usage([:]))
    }

    func testAnHourAtNormalPaceRunsQuickPassesEveryMinuteAndAFullSyncEveryFifteen() {
        XCTAssertEqual(simulateHour(pace: .normal), Runs(full: 4, assigned: 56, actions: 60))
    }

    func testAnHourAtSlowedPaceRunsFarFewerRefreshes() {
        XCTAssertEqual(simulateHour(pace: .slowed), Runs(full: 2, assigned: 10, actions: 12))
    }

    func testNothingRunsWhilePaused() {
        XCTAssertEqual(simulateHour(pace: .paused(until: reset)), Runs(full: 0, assigned: 0, actions: 0))
        XCTAssertNil(RefreshSchedule.next(
            pace: .paused(until: reset), hasSnapshot: false,
            sinceFull: .infinity, fullSucceeded: false, sinceAssigned: .infinity
        ))
    }

    func testFirstSyncRetriesEveryPassUntilASnapshotExists() {
        XCTAssertEqual(next(hasSnapshot: false, sinceFull: 60, fullSucceeded: false), .full)
        XCTAssertNil(next(hasSnapshot: false, sinceFull: 59, fullSucceeded: false))
    }

    func testFailedFullSyncRetriesSoonerThanASuccessfulOneRepeats() {
        XCTAssertEqual(next(sinceFull: 299, fullSucceeded: false), .assignedOnly)
        XCTAssertEqual(next(sinceFull: 300, fullSucceeded: false), .full)
        XCTAssertEqual(next(sinceFull: 899, fullSucceeded: true), .assignedOnly)
        XCTAssertEqual(next(sinceFull: 900, fullSucceeded: true), .full)
    }

    func testOnScheduleDataIsNeverStale() {
        XCTAssertEqual(health(pace: .normal, full: 1_799, action: 179), .reconciled)
        XCTAssertEqual(health(pace: .normal, full: 1_801, action: 0), .stale)
        XCTAssertEqual(health(pace: .normal, full: 0, action: 181), .stale)
        XCTAssertEqual(health(pace: .slowed, full: 3_599, action: 899), .slowed)
        XCTAssertEqual(health(pace: .slowed, full: 0, action: 901), .stale)
        for pace in [RefreshPace.normal, .slowed] {
            // A pass can start late by however long the previous one took.
            XCTAssertGreaterThan(RefreshSchedule.quickStaleAfter(at: pace), RefreshSchedule.quickInterval(at: pace) + 60)
            XCTAssertGreaterThan(RefreshSchedule.fullStaleAfter(at: pace), RefreshSchedule.fullInterval(at: pace) + 60)
        }
    }

    func testPausedStatusReplacesStaleAndErrorStatesOnceDataIsVerified() {
        let paused = RefreshPace.paused(until: reset)
        XCTAssertEqual(health(pace: paused, full: 3_600, action: 3_600), .paused(until: reset))
        XCTAssertEqual(
            health(pace: paused, full: 0, action: 0, actionError: "limit", syncError: "limit"), .paused(until: reset)
        )
        XCTAssertEqual(health(pace: .slowed, full: 0, action: 0, syncError: "offline"), .syncError)
    }

    private struct Runs: Equatable { var full: Int; var assigned: Int; var actions: Int }

    /// Steps through an hour of one-minute passes after a full refresh at launch.
    private func simulateHour(pace: RefreshPace) -> Runs {
        var runs = Runs(full: 0, assigned: 0, actions: 0)
        var lastFull = 0.0, lastAssigned = 0.0, lastAction = 0.0
        for time in stride(from: 60.0, through: 3_600, by: RefreshSchedule.passInterval) {
            switch RefreshSchedule.next(
                pace: pace, hasSnapshot: true, sinceFull: time - lastFull,
                fullSucceeded: true, sinceAssigned: time - lastAssigned
            ) {
            case .full: runs.full += 1; lastFull = time; lastAssigned = time
            case .assignedOnly: runs.assigned += 1; lastAssigned = time
            case nil: break
            }
            if RefreshSchedule.isQuickRefreshDue(pace: pace, elapsed: time - lastAction) {
                runs.actions += 1
                lastAction = time
            }
        }
        return runs
    }

    private func next(
        hasSnapshot: Bool = true, sinceFull: TimeInterval, fullSucceeded: Bool
    ) -> ScheduledRefresh? {
        RefreshSchedule.next(
            pace: .normal, hasSnapshot: hasSnapshot, sinceFull: sinceFull,
            fullSucceeded: fullSucceeded, sinceAssigned: 60
        )
    }

    private func health(
        pace: RefreshPace, full: TimeInterval, action: TimeInterval,
        actionError: String? = nil, syncError: String? = nil
    ) -> AppModel.SyncHealth {
        AppModel.resolveSyncHealth(
            dataVerified: true, fullSyncDate: now.addingTimeInterval(-full),
            actionSyncDate: now.addingTimeInterval(-action), actionConfigured: true,
            actionError: actionError, syncError: syncError, pace: pace, now: now
        )
    }

    private func usage(_ headers: [String: String]) -> GitHubPointUsage? {
        GitHubPointUsage(response: HTTPURLResponse(
            url: URL(string: "https://api.github.com/graphql")!, statusCode: 200, httpVersion: nil, headerFields: headers
        )!)
    }
}
