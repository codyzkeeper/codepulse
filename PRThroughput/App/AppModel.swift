import AppKit
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    enum SyncHealth: Equatable {
        case reconciled
        /// Up to date, but refreshing less often to save shared GitHub points.
        case slowed
        /// Automatic refreshes are on hold to save shared GitHub points.
        case paused(until: Date)
        case actionError
        case syncError
        case stale
        case unverified
    }

    enum ConnectionState: Equatable {
        case disconnected
        /// Reaching GitHub with the saved sign-in, for example while the network comes up after login.
        case connecting
        case authorizing
        case connected
    }

    @Published var connectionState: ConnectionState = .disconnected
    @Published var snapshot: AppSnapshot?
    @Published var selectedRange: WindowRange = .days7
    @Published var isSyncing = false
    @Published var errorMessage: String?
    @Published var deviceAuthorization: DeviceAuthorization?
    @Published var transientKind: TransientEventKind?
    @Published private(set) var notificationAuthorizationStatus = "Checking…"
    @Published private(set) var actionConfiguration: ActionNotificationConfiguration
    @Published private(set) var metricExclusions: MetricRepositoryExclusions
    /// Repositories turned back on whose pull requests the next full sync restores.
    @Published private(set) var restoringRepositories: [String] = []
    @Published private(set) var labelCatalog: [GitHubLabelCatalogEntry] = []
    @Published private(set) var isLoadingLabelCatalog = false
    @Published private(set) var labelCatalogError: String?
    @Published private(set) var isDataVerified = false
    @Published var refreshPace: RefreshPace = .normal
    @Published private(set) var isPopoverPresented = false
    @Published var oauthClientID: String {
        didSet { UserDefaults.standard.set(oauthClientID, forKey: "github.oauthClientID") }
    }

    nonisolated static let signInAgainMessage = "GitHub has been rejecting Codepulse’s sign-in. Sign in again to resume syncing."

    private let tokenStore: KeychainTokenStore
    private let makeAPI: @Sendable (String) -> GitHubAPI
    private let sessionTiming: SessionTiming
    private let snapshotStore: SnapshotStore?
    private let notifications = LocalNotificationService()
    private var coordinator: SyncCoordinator?
    private var refreshLoop: Task<Void, Never>?
    private var actionRefreshLoop: Task<Void, Never>?
    private var signInTask: Task<Void, Never>?
    private var sessionRestoreTask: Task<Void, Never>?
    private var authorizationRejections = AuthorizationRejectionStreak()
    private var transientResetTask: Task<Void, Never>?
    private var signInAttemptID: UUID?
    private var activeSessionID: UUID?
    private var activeSyncID: UUID?
    private var activeActionSyncID: UUID?
    private var labelCatalogSessionID: UUID?
    private var lastFullRefresh: (startedAt: ContinuousClock.Instant, succeeded: Bool)?
    private var lastAssignedRefresh: ContinuousClock.Instant?
    private var lastActionRefresh: ContinuousClock.Instant?
    private var hasStarted = false
    private var isFullRefreshRequested = false

    convenience init() {
        self.init(snapshotStore: try? SnapshotStore(), actionConfiguration: .load())
    }

    init(
        snapshotStore: SnapshotStore?,
        actionConfiguration: ActionNotificationConfiguration,
        metricExclusions: MetricRepositoryExclusions = .load(),
        tokenStore: KeychainTokenStore = KeychainTokenStore(),
        makeAPI: @escaping @Sendable (String) -> GitHubAPI = { GitHubAPI(token: $0) },
        sessionTiming: SessionTiming = .standard
    ) {
        self.tokenStore = tokenStore
        self.makeAPI = makeAPI
        self.sessionTiming = sessionTiming
        self.snapshotStore = snapshotStore
        self.actionConfiguration = actionConfiguration
        self.metricExclusions = metricExclusions
        let configured = Bundle.main.object(forInfoDictionaryKey: "GITHUB_CLIENT_ID") as? String
        oauthClientID = Self.resolveOAuthClientID(
            saved: UserDefaults.standard.string(forKey: "github.oauthClientID"),
            configured: configured
        )
        notifications.setOpenHandler { [weak self] identifier in
            self?.markSystemNotificationSeen(identifier)
        }
        Task { await refreshNotificationAuthorizationStatus() }
    }

    nonisolated static func resolveOAuthClientID(saved: String?, configured: String?) -> String {
        for candidate in [saved, configured] {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty, trimmed != "$(GITHUB_CLIENT_ID)" { return trimmed }
        }
        return ""
    }

    var assignedCount: Int { snapshot?.assignedCount ?? 0 }

    var hasBundledOAuthClientID: Bool {
        let configured = Bundle.main.object(forInfoDictionaryKey: "GITHUB_CLIENT_ID") as? String
        return !Self.resolveOAuthClientID(saved: nil, configured: configured).isEmpty
    }

    var unacknowledgedItems: [AttentionItem] {
        (snapshot?.attentionItems.filter(Self.isVisibleInAttentionFeed) ?? []).sorted { lhs, rhs in
            let left = lhs.applications.map(\.notificationLevel.priority).min() ?? .max
            let right = rhs.applications.map(\.notificationLevel.priority).min() ?? .max
            if left != right { return left < right }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return (lhs.repository, lhs.pullRequestNumber ?? 0) < (rhs.repository, rhs.pullRequestNumber ?? 0)
        }
    }

    var unseenItems: [AttentionItem] {
        snapshot?.attentionItems.filter(Self.hasUnseenAttention) ?? []
    }

    /// Menu-bar persistence follows the active GitHub label, not local seen
    /// state. A persistent action label therefore keeps the colored dot visible
    /// until a refresh confirms that GitHub removed the label or closed the PR.
    var persistentAttentionItems: [AttentionItem] {
        snapshot?.attentionItems.filter(Self.hasPersistentAttention) ?? []
    }

    nonisolated static func isVisibleInAttentionFeed(_ item: AttentionItem) -> Bool {
        guard item.isActive else { return false }
        guard item.kind == .actionLabels else { return true }
        return item.applications.contains { $0.notificationLevel.hasPersistentSurfaces }
    }

    nonisolated static func hasUnseenAttention(_ item: AttentionItem) -> Bool {
        guard item.isUnseen else { return false }
        guard item.kind == .actionLabels else { return true }
        return item.applications.contains { $0.notificationLevel.hasPersistentSurfaces && $0.isUnseen }
    }

    nonisolated static func hasPersistentAttention(_ item: AttentionItem) -> Bool {
        guard item.isActive else { return false }
        guard item.kind == .actionLabels else { return false }
        return item.applications.contains { $0.notificationLevel.hasPersistentSurfaces }
    }

    /// Returns the active persistent label with the highest user-configured
    /// priority. The settings order is the only priority input. Cached facts
    /// for labels no longer present in settings are ignored defensively.
    var highestPriorityPersistentApplication: ActionLabelApplication? {
        Self.highestPriorityPersistentApplication(
            in: persistentAttentionItems,
            rules: actionConfiguration.enabledRules
        )
    }

    nonisolated static func highestPriorityPersistentApplication(
        in items: [AttentionItem],
        rules: [ActionLabelRuleConfiguration]
    ) -> ActionLabelApplication? {
        let priorityByLabel = Dictionary(
            uniqueKeysWithValues: rules.enumerated().map { ($0.element.id, $0.offset) }
        )
        return items
            .flatMap(\.applications)
            .filter {
                $0.notificationLevel.hasPersistentSurfaces && priorityByLabel[$0.labelKey] != nil
            }
            .min { lhs, rhs in
                let lhsPriority = priorityByLabel[lhs.labelKey] ?? Int.max
                let rhsPriority = priorityByLabel[rhs.labelKey] ?? Int.max
                if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                if lhs.labelKey != rhs.labelKey { return lhs.labelKey < rhs.labelKey }
                if lhs.colorHex != rhs.colorHex { return lhs.colorHex < rhs.colorHex }
                return lhs.labelEventID < rhs.labelEventID
            }
    }

    var syncHealth: SyncHealth {
        Self.resolveSyncHealth(
            dataVerified: isDataVerified,
            fullSyncDate: snapshot?.metadata.lastSuccessfulSync,
            actionSyncDate: snapshot?.metadata.lastSuccessfulActionLabelSync,
            actionConfigured: actionConfiguration.isConfigured,
            actionError: snapshot?.metadata.lastActionLabelError,
            syncError: snapshot?.metadata.lastError,
            pace: refreshPace,
            now: Date()
        )
    }

    var syncHealthHelp: String {
        switch syncHealth {
        case .reconciled:
            return "Source facts and all displayed metric equations passed reconciliation checks."
        case .slowed:
            return "Your GitHub account has used over half of its shared hourly API points, so Codepulse is refreshing less often until they reset. Totals are reconciled. Choose Refresh to update now."
        case let .paused(until):
            let explanation = Self.pausedExplanation(until: until)
            let lastError = snapshot?.metadata.lastActionLabelError ?? snapshot?.metadata.lastError
            return lastError.map { "\(explanation) The last refresh reported: \($0)" } ?? explanation
        case .actionError:
            let detail = snapshot?.metadata.lastActionLabelError ?? "The GitHub label notification refresh failed."
            return "GitHub label notifications are showing the last verified state until refresh succeeds. \(detail)"
        case .syncError:
            return snapshot?.metadata.lastError ?? "The latest GitHub sync failed. Previously verified totals are being shown."
        case .stale:
            return "One or more GitHub data lanes have not completed a recent successful sync."
        case .unverified:
            return "The app has not completed a verified sync yet."
        }
    }

    nonisolated static func resolveSyncHealth(
        dataVerified: Bool,
        fullSyncDate: Date?,
        actionSyncDate: Date?,
        actionConfigured: Bool,
        actionError: String?,
        syncError: String?,
        pace: RefreshPace = .normal,
        now: Date
    ) -> SyncHealth {
        // While paused nothing retries by design, so an earlier failure or old data
        // is expected and is not presented as a new problem.
        if case let .paused(until) = pace, dataVerified { return .paused(until: until) }
        if actionError != nil { return .actionError }
        if syncError != nil { return .syncError }
        guard dataVerified else { return .unverified }
        guard let fullSyncDate,
              now.timeIntervalSince(fullSyncDate) <= RefreshSchedule.fullStaleAfter(at: pace) else { return .stale }
        if actionConfigured {
            guard let actionSyncDate,
                  now.timeIntervalSince(actionSyncDate) <= RefreshSchedule.quickStaleAfter(at: pace) else { return .stale }
        }
        return pace == .slowed ? .slowed : .reconciled
    }

    nonisolated static func pausedExplanation(until date: Date) -> String {
        "Your GitHub account has used most of its shared hourly API points, so Codepulse paused automatic refreshes until \(date.formatted(date: .omitted, time: .shortened)) to leave room for your other GitHub tools. Choose Refresh to update now."
    }

    func start() async {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard !hasStarted else { return }
        hasStarted = true
        let task = Task { await self.restoreSession() }
        sessionRestoreTask = task
        await task.value
    }

    /// Connects with the saved token and keeps retrying while the failure can
    /// clear on its own (see `SessionRestoreDisposition`). The token is only
    /// replaced by a new sign-in or removed by Sign out; a sustained rejection
    /// (see `AuthorizationRejectionStreak`) or a failure that retrying cannot
    /// fix shows the sign-in screen with the reason.
    func restoreSession() async {
        var attempt = 0
        while !Task.isCancelled {
            var delay = sessionTiming.reconnectDelay(afterAttempt: attempt)
            do {
                guard let token = try tokenStore.load() else {
                    connectionState = .disconnected
                    return
                }
                connectionState = .connecting
                try await connect(token: token)
                return
            } catch {
                guard !Task.isCancelled else { return }
                switch SessionRestoreDisposition.resolve(error) {
                case .rejected:
                    guard !recordAuthorizationRejection() else { return }
                    errorMessage = "GitHub didn’t accept the saved sign-in. Checking again…"
                case let .retry(notBefore):
                    errorMessage = Self.reconnectMessage(for: error)
                    if let notBefore {
                        delay = max(delay, .seconds(max(0, notBefore.timeIntervalSinceNow)))
                    }
                case .stop:
                    errorMessage = error.localizedDescription
                    connectionState = .disconnected
                    return
                }
            }
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            attempt += 1
        }
    }

    nonisolated static func reconnectMessage(for error: Error) -> String {
        if let keychainError = error as? KeychainTokenError, keychainError.isTemporarilyUnavailable {
            return "Waiting for the macOS Keychain to unlock."
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return "Waiting for a network connection."
            default:
                return "Can’t reach GitHub. Retrying automatically."
            }
        }
        return "\(error.localizedDescription) Retrying automatically."
    }

    func signIn() {
        guard signInTask == nil else { return }
        let attemptID = UUID()
        signInAttemptID = attemptID
        errorMessage = nil
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
        authorizationRejections.reset()
        connectionState = .authorizing
        signInTask = Task { [weak self] in
            guard let self else { return }
            var savedToken: String?
            defer {
                if self.signInAttemptID == attemptID {
                    self.signInTask = nil
                    self.signInAttemptID = nil
                }
            }
            do {
                let clientID = Self.resolveOAuthClientID(saved: self.oauthClientID, configured: nil)
                let service = OAuthDeviceFlowService(clientID: clientID)
                let authorization = try await service.begin()
                try Task.checkCancellation()
                self.deviceAuthorization = authorization
                NSWorkspace.shared.open(authorization.verificationURL)
                let token = try await service.waitForToken(authorization)
                try Task.checkCancellation()
                try self.tokenStore.save(token)
                savedToken = token
                try Task.checkCancellation()
                self.deviceAuthorization = nil
                await self.restoreSession()
                try Task.checkCancellation()
            } catch is CancellationError {
                if let savedToken { _ = try? self.tokenStore.delete(ifMatching: savedToken) }
                if self.signInAttemptID == attemptID { self.connectionState = .disconnected }
            } catch {
                if let savedToken { _ = try? self.tokenStore.delete(ifMatching: savedToken) }
                if self.signInAttemptID == attemptID {
                    self.errorMessage = error.localizedDescription
                    self.connectionState = .disconnected
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
        refreshLoop?.cancel()
        actionRefreshLoop?.cancel()
        signInTask = nil
        refreshLoop = nil
        actionRefreshLoop = nil
        signInAttemptID = nil
        activeSessionID = nil
        activeSyncID = nil
        activeActionSyncID = nil
        isSyncing = false
        coordinator = nil
        deviceAuthorization = nil
        connectionState = .disconnected
    }

    /// Refreshes everything the user can see, even while automatic refreshes are paused.
    func refreshNow() async {
        await refresh()
        await refreshActionsOnly()
        await updateRefreshPace()
    }

    func refresh() async {
        guard let coordinator, let sessionID = activeSessionID, let syncID = beginSync() else { return }
        defer { endSync(syncID) }
        let startedAt = ContinuousClock.now
        lastFullRefresh = (startedAt, succeeded: false)
        lastAssignedRefresh = startedAt
        errorMessage = nil
        isFullRefreshRequested = false
        let previous = snapshot
        do {
            let needsActionAuthority = previous == nil
                || previous?.metadata.lastSuccessfulActionLabelSync == nil
                || previous?.metadata.actionConfigurationRevision != actionConfiguration.revision
            let result = try await coordinator.refresh(
                previous: previous,
                configuration: actionConfiguration,
                includeActionAuthority: needsActionAuthority,
                exclusions: metricExclusions
            )
            guard activeSessionID == sessionID, connectionState == .connected else { return }
            guard result.snapshot.metadata.actionConfigurationRevision == actionConfiguration.revision else {
                DispatchQueue.main.async { [weak self] in Task { await self?.refreshAssignedOnly() } }
                return
            }
            let currentBeforePublish = snapshot
            let merged = Self.mergeLocalPresentation(into: result.snapshot, current: currentBeforePublish)
                .excludingRepositories(metricExclusions)
            try SnapshotReconciler.requireValid(merged, actionConfiguration: actionConfiguration)
            try snapshotStore?.save(merged)
            snapshot = merged
            lastFullRefresh = (startedAt, succeeded: true)
            isDataVerified = true
            authorizationRejections.reset()
            if !isFullRefreshRequested { restoringRepositories = [] }
            await reconcileSystemNotifications(previous: currentBeforePublish, sessionID: sessionID)
            showTransient(result.transientEvents)
        } catch {
            handleSyncFailure(error, sessionID: sessionID)
        }
    }

    func acknowledge(_ item: AttentionItem, open: Bool = true) {
        if open {
            guard GitHubPullRequestURL.isSafe(item.url), NSWorkspace.shared.open(item.url) else {
                errorMessage = "Could not open this pull request in your browser."
                return
            }
        }
        guard var updated = snapshot,
              let revisionID = item.revisionID,
              let index = updated.attentionItems.firstIndex(where: { $0.id == item.id }),
              updated.attentionItems[index].revisionID == revisionID else { return }
        if item.kind == .actionLabels {
            let mutation = updated.attentionItems[index].markingSeen(revision: revisionID, at: Date())
            guard mutation.didMutate else { return }
            updated.attentionItems[index] = mutation.item
        } else {
            updated.attentionItems[index].seenRevisionID = revisionID
            updated.attentionItems[index].acknowledgedRevisionID = revisionID
            updated.attentionItems[index].acknowledgedAt = Date()
        }
        do {
            try snapshotStore?.save(updated)
            snapshot = updated
        } catch {
            errorMessage = "Could not save acknowledgement: \(error.localizedDescription)"
            return
        }
        notifications.remove(id: systemNotificationID(for: item, accountID: updated.viewer.id))
    }

    func markSeen(_ item: AttentionItem) {
        guard isPopoverPresented, item.isUnseen,
              var updated = snapshot,
              let revisionID = item.revisionID,
              let index = updated.attentionItems.firstIndex(where: { $0.id == item.id }),
              updated.attentionItems[index].revisionID == revisionID else { return }
        if item.kind == .actionLabels {
            let mutation = updated.attentionItems[index].markingSeen(revision: revisionID, at: Date())
            guard mutation.didMutate else { return }
            updated.attentionItems[index] = mutation.item
        } else {
            updated.attentionItems[index].seenRevisionID = revisionID
        }
        do {
            try snapshotStore?.save(updated)
            snapshot = updated
            notifications.remove(id: systemNotificationID(for: item, accountID: updated.viewer.id))
        } catch {
            errorMessage = "Could not save notification state: \(error.localizedDescription)"
        }
    }

    func setPopoverPresented(_ presented: Bool) {
        isPopoverPresented = presented
        guard presented else { return }
        Task {
            await updateRefreshPace()
            guard !refreshPace.isPaused else { return }
            await refreshAssignedOnly()
            await updateRefreshPace()
        }
    }

    func acknowledgeAll() {
        guard var updated = snapshot else { return }
        let activeIndices = updated.attentionItems.indices.filter {
            Self.isVisibleInAttentionFeed(updated.attentionItems[$0])
        }
        let notificationIDs = activeIndices.map {
            systemNotificationID(for: updated.attentionItems[$0], accountID: updated.viewer.id)
        }
        for index in activeIndices {
            guard let revisionID = updated.attentionItems[index].revisionID else { continue }
            if updated.attentionItems[index].kind == .actionLabels {
                updated.attentionItems[index] = updated.attentionItems[index]
                    .markingSeen(revision: revisionID, at: Date()).item
            } else {
                updated.attentionItems[index].seenRevisionID = revisionID
                updated.attentionItems[index].acknowledgedRevisionID = revisionID
                updated.attentionItems[index].acknowledgedAt = Date()
            }
        }
        do {
            try snapshotStore?.save(updated)
            snapshot = updated
            for id in notificationIDs { notifications.remove(id: id) }
        } catch {
            errorMessage = "Could not save acknowledgements: \(error.localizedDescription)"
        }
    }

    func openAllAttentionItems() {
        let targets = AttentionBrowserPlan.targets(for: unacknowledgedItems)
        let urls = targets.map(\.url)
        guard let first = urls.first else { return }
        guard let browserURL = NSWorkspace.shared.urlForApplication(toOpen: first) else {
            errorMessage = "No browser is available to open these pull requests."
            return
        }
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: browserURL,
            configuration: NSWorkspace.OpenConfiguration()
        ) { [weak self] _, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.errorMessage = "Could not open all pull requests: \(error.localizedDescription)"
                } else {
                    self?.markAttentionTargetsSeen(targets)
                }
            }
        }
    }

    private func markAttentionTargetsSeen(_ targets: [AttentionBrowserTarget]) {
        guard var updated = snapshot else { return }
        let mutation = AttentionAcknowledgementPlan.markingSeen(
            targets: targets,
            in: updated.attentionItems,
            at: Date()
        )
        guard !mutation.markedItemIDs.isEmpty else { return }
        updated.attentionItems = mutation.items
        let markedIDs = Set(mutation.markedItemIDs)
        let notificationIDs = updated.attentionItems.filter { markedIDs.contains($0.id) }.map {
            systemNotificationID(for: $0, accountID: updated.viewer.id)
        }
        do {
            try snapshotStore?.save(updated)
            snapshot = updated
            for id in notificationIDs { notifications.remove(id: id) }
        } catch {
            errorMessage = "Could not save notification state: \(error.localizedDescription)"
        }
    }

    func saveActionConfiguration(_ configuration: ActionNotificationConfiguration) throws {
        let priorRevision = actionConfiguration.revision
        let configuration = try configuration.validated()
        try configuration.save()
        actionConfiguration = configuration
        // Reordering labels only changes menu-bar presentation priority. Keep
        // verified rows, local seen state, and delivered notifications intact.
        guard configuration.revision != priorRevision else { return }
        notifications.removeAll()
        if var updated = snapshot {
            updated.attentionItems = []
            updated.metadata.actionConfigurationRevision = configuration.revision
            updated.metadata.lastSuccessfulActionLabelSync = nil
            updated.metadata.lastActionLabelError = nil
            // Configuration is authoritative immediately. Never leave rows from the
            // previous authority visible merely because the derived cache write fails.
            snapshot = updated
            do {
                try snapshotStore?.save(updated)
            } catch {
                errorMessage = "The action-label configuration was saved, but the derived cache could not be cleared: \(error.localizedDescription)"
            }
        }
        // A settings window can emit several autosaves in quick succession (for
        // example, selecting a label and immediately choosing its behavior).
        // If one action refresh is already in flight, the next call is skipped by
        // the single-flight guard. Retry once when the saved revision changed so
        // the newest configuration is refreshed immediately instead of waiting
        // for the next background pass.
        let savedRevision = configuration.revision
        Task { [weak self] in
            guard let self else { return }
            await self.refreshActionsOnly()
            guard self.actionConfiguration.revision != savedRevision else { return }
            await self.refreshActionsOnly()
        }
    }

    /// Repositories that hold the viewer's authored pull requests, with how many
    /// each contributes, plus every excluded repository so it can be restored.
    var metricRepositoryChoices: [MetricRepositoryChoice] {
        let authored = (snapshot?.pullRequests ?? []).filter {
            $0.authorID == snapshot?.viewer.id && !metricExclusions.excludes($0.repository)
        }
        let counts = Dictionary(grouping: authored, by: \.repository).mapValues(\.count)
        let counted = counts.map { MetricRepositoryChoice(repository: $0.key, pullRequestCount: $0.value, isCounted: true) }
        let restoring = restoringRepositories
            .filter { repository in !counts.keys.contains { $0.caseInsensitiveCompare(repository) == .orderedSame } }
            .map { MetricRepositoryChoice(repository: $0, pullRequestCount: nil, isCounted: true) }
        let excluded = metricExclusions.repositories.map {
            MetricRepositoryChoice(repository: $0, pullRequestCount: nil, isCounted: false)
        }
        return (counted + restoring + excluded).sorted { $0.repository.lowercased() < $1.repository.lowercased() }
    }

    func setRepository(_ repository: String, counted: Bool) {
        let updated = metricExclusions.setting(repository, excluded: !counted)
        guard updated != metricExclusions else { return }
        updated.save()
        metricExclusions = updated
        restoringRepositories.removeAll { $0.caseInsensitiveCompare(repository) == .orderedSame }
        if counted { restoringRepositories.append(repository) }
        if var current = snapshot {
            // Exclusion is immediate and local. Restoring a repository needs its
            // pull requests and timelines from GitHub, so it waits for the refresh.
            current = current.excludingRepositories(updated)
            snapshot = current
            do {
                try snapshotStore?.save(current)
            } catch {
                errorMessage = "The repository setting was saved, but the derived cache could not be updated: \(error.localizedDescription)"
            }
        }
        // A sync already in flight used the previous setting; run another once it ends.
        isFullRefreshRequested = true
        Task { [weak self] in await self?.refresh() }
    }

    func refreshLabelCatalog(force: Bool = false) async {
        guard let coordinator, let sessionID = activeSessionID, connectionState == .connected else { return }
        guard !isLoadingLabelCatalog else { return }
        if !force, labelCatalogSessionID == sessionID { return }
        isLoadingLabelCatalog = true
        defer { isLoadingLabelCatalog = false }
        do {
            let catalog = try await coordinator.labelCatalog(organization: "Keeper-Dating")
            guard activeSessionID == sessionID, connectionState == .connected else { return }
            labelCatalog = catalog
            labelCatalogSessionID = sessionID
            labelCatalogError = nil
        } catch {
            guard activeSessionID == sessionID, connectionState == .connected else { return }
            labelCatalogError = error.localizedDescription
        }
    }

    func signOut() {
        signInTask?.cancel()
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
        authorizationRejections.reset()
        refreshLoop?.cancel()
        actionRefreshLoop?.cancel()
        transientResetTask?.cancel()
        signInTask = nil
        refreshLoop = nil
        actionRefreshLoop = nil
        transientResetTask = nil
        signInAttemptID = nil
        activeSessionID = nil
        activeSyncID = nil
        activeActionSyncID = nil
        isSyncing = false
        coordinator = nil
        var signOutErrors: [String] = []
        do { try tokenStore.delete() } catch { signOutErrors.append(error.localizedDescription) }
        do { try snapshotStore?.deleteAll() } catch { signOutErrors.append(error.localizedDescription) }
        notifications.removeAll()
        snapshot = nil
        labelCatalog = []
        labelCatalogSessionID = nil
        labelCatalogError = nil
        isDataVerified = false
        refreshPace = .normal
        transientKind = nil
        errorMessage = signOutErrors.isEmpty ? nil : "Sign-out cleanup was incomplete: \(signOutErrors.joined(separator: " "))"
        deviceAuthorization = nil
        connectionState = .disconnected
    }

    private func connect(token: String) async throws {
        let api = makeAPI(token)
        let viewer = try await api.viewer()
        try Task.checkCancellation()
        authorizationRejections.reset()
        errorMessage = nil
        let cached = try snapshotStore?.load(accountID: viewer.id)
        try Task.checkCancellation()
        let sessionID = UUID()
        activeSessionID = sessionID
        if var cached {
            var cacheChanged = false
            if cached.metadata.actionAuthorityVersion != 1 {
                cached.attentionItems = []
                cached.metadata.lastNotificationSync = nil
                cached.metadata.actionAuthorityVersion = 1
                cacheChanged = true
                notifications.removeAll()
            }
            if cached.metadata.actionConfigurationRevision != actionConfiguration.revision {
                cached.attentionItems = []
                cached.metadata.actionConfigurationRevision = actionConfiguration.revision
                cached.metadata.lastSuccessfulActionLabelSync = nil
                cached.metadata.lastActionLabelError = nil
                cacheChanged = true
                notifications.removeAll()
            }
            let scoped = cached.excludingRepositories(metricExclusions)
            if scoped.pullRequests.count != cached.pullRequests.count {
                cached = scoped
                cacheChanged = true
            }
            if cacheChanged { try snapshotStore?.save(cached) }
            let report = cached.reconciliation()
            if report.isValid {
                snapshot = cached
                isDataVerified = true
            } else {
                snapshot = nil
                isDataVerified = false
                errorMessage = DataIntegrityError(issues: report.issues).localizedDescription
            }
        } else {
            snapshot = nil
            isDataVerified = false
        }
        coordinator = SyncCoordinator(api: api)
        connectionState = .connected
        await notifications.requestAuthorizationIfNeeded()
        await refreshNotificationAuthorizationStatus()
        guard activeSessionID == sessionID else { return }
        lastFullRefresh = nil
        lastAssignedRefresh = nil
        lastActionRefresh = nil
        await updateRefreshPace()
        // Verified cached totals can wait out a pause; an empty dashboard cannot.
        if snapshot == nil || !refreshPace.isPaused {
            await refreshNow()
            guard activeSessionID == sessionID else { return }
        }
        Task { @MainActor [weak self] in
            await self?.refreshLabelCatalog()
        }
        startRefreshLoop()
        startActionRefreshLoop()
    }

    private func startRefreshLoop() {
        refreshLoop?.cancel()
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(RefreshSchedule.passInterval))
                guard !Task.isCancelled else { return }
                await self?.runScheduledRefresh()
            }
        }
    }

    private func startActionRefreshLoop() {
        actionRefreshLoop?.cancel()
        actionRefreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(RefreshSchedule.passInterval))
                guard !Task.isCancelled else { return }
                await self?.runScheduledActionRefresh()
            }
        }
    }

    func runScheduledRefresh() async {
        guard let pace = await currentRefreshPace() else { return }
        switch RefreshSchedule.next(
            pace: pace,
            hasSnapshot: snapshot != nil,
            sinceFull: Self.elapsed(since: lastFullRefresh?.startedAt),
            fullSucceeded: lastFullRefresh?.succeeded ?? false,
            sinceAssigned: Self.elapsed(since: lastAssignedRefresh)
        ) {
        case .full: await refresh()
        case .assignedOnly: await refreshAssignedOnly()
        case nil: return await updateRefreshPace()
        }
        await finishScheduledRefresh()
    }

    func runScheduledActionRefresh() async {
        guard let pace = await currentRefreshPace() else { return }
        guard RefreshSchedule.isQuickRefreshDue(pace: pace, elapsed: Self.elapsed(since: lastActionRefresh)) else {
            return await updateRefreshPace()
        }
        await refreshActionsOnly()
        await finishScheduledRefresh()
    }

    private func finishScheduledRefresh() async {
        await updateRefreshPace()
        // Nothing will retry until the reset, so the calm paused status replaces an
        // error this pass left behind. Errors from a manual refresh stay visible.
        if refreshPace.isPaused { errorMessage = nil }
    }

    private func currentRefreshPace() async -> RefreshPace? {
        guard let coordinator else { return nil }
        return RefreshPace.resolve(usages: await coordinator.pointUsages(), now: Date())
    }

    private func updateRefreshPace() async {
        guard let pace = await currentRefreshPace(), pace != refreshPace else { return }
        refreshPace = pace
    }

    private static func elapsed(since instant: ContinuousClock.Instant?) -> TimeInterval {
        guard let instant else { return .infinity }
        return instant.duration(to: .now) / .seconds(1)
    }

    private func refreshNotificationAuthorizationStatus() async {
        notificationAuthorizationStatus = await notifications.authorizationStatusDescription()
    }

    private func refreshAssignedOnly() async {
        guard let coordinator, let snapshot, let sessionID = activeSessionID, let syncID = beginSync() else { return }
        defer { endSync(syncID) }
        lastAssignedRefresh = .now
        do {
            let result = try await coordinator.refreshAssigned(
                previous: snapshot,
                configuration: actionConfiguration,
                includeActionAuthority: false
            )
            guard activeSessionID == sessionID, connectionState == .connected else { return }
            guard result.snapshot.metadata.actionConfigurationRevision == actionConfiguration.revision else {
                DispatchQueue.main.async { [weak self] in Task { await self?.refreshAssignedOnly() } }
                return
            }
            let currentBeforePublish = self.snapshot
            // Exclusions may change while this request is in flight.
            let merged = Self.mergeLocalPresentation(into: result.snapshot, current: currentBeforePublish)
                .excludingRepositories(metricExclusions)
            try SnapshotReconciler.requireValid(merged, actionConfiguration: actionConfiguration)
            try snapshotStore?.save(merged)
            self.snapshot = merged
            isDataVerified = true
            authorizationRejections.reset()
            errorMessage = merged.metadata.lastError
            await reconcileSystemNotifications(previous: currentBeforePublish, sessionID: sessionID)
            showTransient(result.transientEvents)
        } catch {
            handleSyncFailure(error, sessionID: sessionID)
        }
    }

    private func refreshActionsOnly() async {
        guard let coordinator,
              let previous = snapshot,
              let sessionID = activeSessionID,
              activeActionSyncID == nil else { return }
        let syncID = UUID()
        activeActionSyncID = syncID
        lastActionRefresh = .now
        defer {
            if activeActionSyncID == syncID { activeActionSyncID = nil }
        }
        do {
            let authority = try await coordinator.refreshActions(
                previous: previous,
                configuration: actionConfiguration
            )
            guard activeSessionID == sessionID,
                  connectionState == .connected,
                  authority.metadata.actionConfigurationRevision == actionConfiguration.revision,
                  var current = snapshot else { return }
            let currentBeforePublish = current
            current.attentionItems = authority.attentionItems
            current.metadata.actionAuthorityVersion = authority.metadata.actionAuthorityVersion
            current.metadata.actionConfigurationRevision = authority.metadata.actionConfigurationRevision
            current.metadata.lastSuccessfulActionLabelSync = authority.metadata.lastSuccessfulActionLabelSync
            current.metadata.lastActionLabelError = authority.metadata.lastActionLabelError
            current.metadata.actionSearchDisagreementCount = authority.metadata.actionSearchDisagreementCount
            current.metadata.rateState = authority.metadata.rateState
            let merged = Self.mergeLocalPresentation(into: current, current: currentBeforePublish)
            try SnapshotReconciler.requireValid(merged, actionConfiguration: actionConfiguration)
            try snapshotStore?.save(merged)
            snapshot = merged
            isDataVerified = true
            authorizationRejections.reset()
            await reconcileSystemNotifications(previous: currentBeforePublish, sessionID: sessionID)
        } catch {
            handleSyncFailure(error, sessionID: sessionID)
        }
    }

    private func showTransient(_ events: [TransientEvent]) {
        let enabled = events.filter { event in
            let key = "notification.\(event.kind.rawValue).enabled"
            return UserDefaults.standard.object(forKey: key) == nil || UserDefaults.standard.bool(forKey: key)
        }
        guard let last = enabled.last else { return }
        transientResetTask?.cancel()
        transientKind = last.kind
        transientResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.transientKind = nil
        }
    }

    nonisolated static func mergeLocalPresentation(
        into incoming: AppSnapshot,
        current: AppSnapshot?
    ) -> AppSnapshot {
        guard let current else { return incoming }
        var merged = incoming
        if (current.metadata.lastSuccessfulActionLabelSync ?? .distantPast)
            > (incoming.metadata.lastSuccessfulActionLabelSync ?? .distantPast) {
            merged.attentionItems = current.attentionItems
            merged.metadata.actionAuthorityVersion = current.metadata.actionAuthorityVersion
            merged.metadata.actionConfigurationRevision = current.metadata.actionConfigurationRevision
            merged.metadata.lastSuccessfulActionLabelSync = current.metadata.lastSuccessfulActionLabelSync
            merged.metadata.lastActionLabelError = current.metadata.lastActionLabelError
            merged.metadata.actionSearchDisagreementCount = current.metadata.actionSearchDisagreementCount
        }
        let currentByPull = Dictionary(uniqueKeysWithValues: current.attentionItems.compactMap { item in
            item.pullRequestID.map { ($0, item) }
        })
        // `merged` now contains the newest authoritative label facts. Mapping the
        // original `incoming` rows here would undo the timestamp guard above when
        // a slower general sync finishes after the dedicated label refresh.
        merged.attentionItems = merged.attentionItems.map { item in
            guard item.kind == .actionLabels,
                  let pullRequestID = item.pullRequestID,
                  let old = currentByPull[pullRequestID] else { return item }
            let applications = ActionAttentionMerger.mergePresentation(
                incoming: item.applications,
                previous: old.applications
            )
            return AttentionItem.action(
                pullRequestID: pullRequestID,
                title: item.title,
                repository: item.repository,
                number: item.pullRequestNumber ?? 0,
                url: item.url,
                applications: applications,
                deliveredApplicationRevision: nil,
                sourceUpdatedAt: item.actionSourceUpdatedAt
            )
        }
        return merged
    }

    private func reconcileSystemNotifications(previous: AppSnapshot?, sessionID: UUID) async {
        guard let published = snapshot, activeSessionID == sessionID else { return }
        let configurationRevision = published.metadata.actionConfigurationRevision
        let accountID = published.viewer.id
        let incomingIDs = Set(published.attentionItems.compactMap(\.pullRequestID))
        for old in previous?.attentionItems ?? [] where old.kind == .actionLabels {
            guard let pullRequestID = old.pullRequestID else { continue }
            let current = published.attentionItems.first { $0.pullRequestID == pullRequestID }
            if !incomingIDs.contains(pullRequestID) || current?.isUnseen != true {
                notifications.remove(id: ActionNotificationIdentifier.value(
                    accountID: accountID, pullRequestID: pullRequestID
                ))
            }
        }

        let candidates = published.attentionItems.filter { item in
            item.kind == .actionLabels && item.hasUndeliveredApplication
        }
        for item in candidates {
            guard item.kind == .actionLabels, item.hasUndeliveredApplication else { continue }
            if await notifications.deliver(item, accountID: accountID) {
                guard activeSessionID == sessionID,
                      actionConfiguration.revision == configurationRevision,
                      var latest = snapshot,
                      let index = latest.attentionItems.firstIndex(where: { $0.id == item.id }),
                      latest.attentionItems[index].revisionID == item.revisionID,
                      latest.attentionItems[index].isUnseen else {
                    notifications.remove(id: systemNotificationID(for: item, accountID: accountID))
                    continue
                }
                latest.attentionItems[index] = latest.attentionItems[index]
                    .markingUndeliveredApplicationsDelivered(at: Date())
                snapshot = latest
                do {
                    try snapshotStore?.save(latest)
                } catch {
                    errorMessage = "Could not save notification delivery state: \(error.localizedDescription)"
                }
            }
        }
    }

    private func systemNotificationID(for item: AttentionItem, accountID: String) -> String {
        guard item.kind == .actionLabels, let pullRequestID = item.pullRequestID else { return item.notificationID }
        return ActionNotificationIdentifier.value(accountID: accountID, pullRequestID: pullRequestID)
    }

    private func markSystemNotificationSeen(_ identifier: String) {
        guard var updated = snapshot,
              let index = updated.attentionItems.firstIndex(where: {
                  systemNotificationID(for: $0, accountID: updated.viewer.id) == identifier
              }),
              let revisionID = updated.attentionItems[index].revisionID else { return }
        let mutation = updated.attentionItems[index].markingSeen(revision: revisionID, at: Date())
        guard mutation.didMutate else { return }
        updated.attentionItems[index] = mutation.item
        do {
            try SnapshotReconciler.requireValid(updated, actionConfiguration: actionConfiguration)
            try snapshotStore?.save(updated)
            snapshot = updated
            notifications.remove(id: identifier)
        } catch {
            errorMessage = "Could not save notification state: \(error.localizedDescription)"
        }
    }

    private func beginSync() -> UUID? {
        guard activeSyncID == nil else { return nil }
        let id = UUID()
        activeSyncID = id
        isSyncing = true
        return id
    }

    private func endSync(_ id: UUID) {
        guard activeSyncID == id else { return }
        activeSyncID = nil
        isSyncing = false
        if isFullRefreshRequested {
            Task { [weak self] in await self?.refresh() }
        }
    }

    nonisolated static func shouldDisconnect(after error: Error) -> Bool {
        guard let apiError = error as? GitHubAPIError else { return false }
        if case .unauthorized = apiError { return true }
        return false
    }

    private func handleSyncFailure(_ error: Error, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        let isRejection = Self.shouldDisconnect(after: error)
        if isRejection {
            if recordAuthorizationRejection() { return }
            // A single rejection is tolerated silently; say so once it repeats.
            guard authorizationRejections.count > 1 else { return }
        }
        let message = isRejection
            ? "GitHub rejected Codepulse’s sign-in. Retrying before asking you to sign in again."
            : error.localizedDescription
        errorMessage = message
        if var cached = snapshot {
            cached.metadata.lastError = message
            snapshot = cached
        }
    }

    /// Records a GitHub rejection of the saved token. Returns true, after
    /// ending the session, once the rejection streak confirms the sign-in is
    /// no longer valid. The token stays in the Keychain so a transient GitHub
    /// problem can never cost the user their sign-in; the next sign-in
    /// replaces it and Sign out removes it.
    private func recordAuthorizationRejection() -> Bool {
        guard authorizationRejections.recordRejection(
            at: SuspendingClock().now,
            timing: sessionTiming
        ) else { return false }
        refreshLoop?.cancel()
        actionRefreshLoop?.cancel()
        refreshLoop = nil
        actionRefreshLoop = nil
        activeSessionID = nil
        activeSyncID = nil
        activeActionSyncID = nil
        isSyncing = false
        coordinator = nil
        authorizationRejections.reset()
        errorMessage = Self.signInAgainMessage
        connectionState = .disconnected
        return true
    }
}
