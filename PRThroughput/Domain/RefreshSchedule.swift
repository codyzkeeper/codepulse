import Foundation

/// GitHub's hourly GraphQL points, as reported with a response. The count is
/// shared by every tool signed in as the same user, even when their limits differ.
struct GitHubPointUsage: Equatable, Sendable {
    let used: Int
    let resetAt: Date?

    init(used: Int, resetAt: Date?) {
        self.used = used
        self.resetAt = resetAt
    }

    /// Returns nil when the response does not say how many points are used.
    init?(response: HTTPURLResponse) {
        func integer(_ field: String) -> Int? {
            response.value(forHTTPHeaderField: field).flatMap(Int.init)
        }
        let derived = integer("x-ratelimit-limit").flatMap { limit in
            integer("x-ratelimit-remaining").map { limit - $0 }
        }
        guard let used = integer("x-ratelimit-used") ?? derived, used >= 0 else { return nil }
        self.used = used
        resetAt = integer("x-ratelimit-reset").map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

/// GitHub can answer the same token from more than one hourly window, each with its
/// own count and reset, so every window seen is kept until it resets.
struct GitHubPointWindows: Equatable, Sendable {
    private(set) var usages: [GitHubPointUsage] = []

    mutating func record(_ usage: GitHubPointUsage, now: Date = Date()) {
        // Concurrent responses can arrive out of order; a window's count only grows.
        let used = usages.filter { $0.resetAt == usage.resetAt && $0.resetAt != nil }.map(\.used).max() ?? 0
        usages.removeAll { open in
            guard let resetAt = open.resetAt else { return true }
            return resetAt == usage.resetAt || resetAt <= now
        }
        usages.append(GitHubPointUsage(used: max(used, usage.used), resetAt: usage.resetAt))
    }
}

/// How eagerly Codepulse refreshes on its own. Tools with a 5,000-point limit are
/// locked out once the shared count passes it, long before a client with a higher
/// limit sees `remaining` reach zero, so the pace follows points used.
enum RefreshPace: Equatable, Sendable {
    case normal
    case slowed
    case paused(until: Date)

    static let slowedAtPointsUsed = 2_500
    static let pausedAtPointsUsed = 4_000

    /// Follows the fullest open window, because the next request may land in any of them.
    static func resolve(usages: [GitHubPointUsage], now: Date) -> Self {
        let open = usages.filter { usage in usage.resetAt.map { $0 > now } ?? true }
        // Without a reset time a pause could never end, so that window only slows down.
        if let until = open.filter({ $0.used >= pausedAtPointsUsed }).compactMap(\.resetAt).max() {
            return .paused(until: until)
        }
        return open.contains { $0.used >= slowedAtPointsUsed } ? .slowed : .normal
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }
}

enum ScheduledRefresh: Equatable, Sendable {
    case assignedOnly
    case full
}

/// When background refreshes run, and how old their data may get before it is stale.
/// Intervals are in seconds and measured from the start of the previous refresh.
enum RefreshSchedule {
    static let passInterval: TimeInterval = 60
    static let fullRetryInterval: TimeInterval = 5 * 60

    /// Assigned pull requests and action labels.
    static func quickInterval(at pace: RefreshPace) -> TimeInterval {
        pace == .normal ? passInterval : 5 * 60
    }

    static func fullInterval(at pace: RefreshPace) -> TimeInterval {
        pace == .normal ? 15 * 60 : 30 * 60
    }

    /// Allows for two missed passes.
    static func quickStaleAfter(at pace: RefreshPace) -> TimeInterval { 3 * quickInterval(at: pace) }

    /// Allows for one missed full sync.
    static func fullStaleAfter(at pace: RefreshPace) -> TimeInterval { 2 * fullInterval(at: pace) }

    static func isQuickRefreshDue(pace: RefreshPace, elapsed: TimeInterval) -> Bool {
        !pace.isPaused && elapsed >= quickInterval(at: pace)
    }

    /// Until the first snapshot exists only a full refresh can make progress, so
    /// it runs at the quick interval.
    static func next(
        pace: RefreshPace,
        hasSnapshot: Bool,
        sinceFull: TimeInterval,
        fullSucceeded: Bool,
        sinceAssigned: TimeInterval
    ) -> ScheduledRefresh? {
        guard !pace.isPaused else { return nil }
        guard hasSnapshot else {
            return isQuickRefreshDue(pace: pace, elapsed: sinceFull) ? .full : nil
        }
        if sinceFull >= (fullSucceeded ? fullInterval(at: pace) : fullRetryInterval) { return .full }
        return isQuickRefreshDue(pace: pace, elapsed: sinceAssigned) ? .assignedOnly : nil
    }
}
