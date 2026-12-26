import Foundation

struct SyncResult: Sendable {
    let snapshot: AppSnapshot
    let transientEvents: [TransientEvent]
}

actor SyncCoordinator {
    private let api: GitHubAPI
    private var priorityTimelineWatchUntil: [String: Date] = [:]
    private var assignedRefreshCount = 0
    private static let timelineBatchSize = 20

    init(api: GitHubAPI) {
        self.api = api
    }

    func labelCatalog(organization: String = "Keeper-Dating") async throws -> [GitHubLabelCatalogEntry] {
        try await api.labelCatalog(organization: organization)
    }

    func pointUsages() async -> [GitHubPointUsage] {
        await api.pointWindows.usages
    }

    /// Recent timeline queries return a suffix whose positions restart at zero.
    /// Rebase that suffix against any overlapping cached event before replacing it,
    /// so equal-timestamp ordering remains stable between full and fast refreshes.
    nonisolated static func mergingTimelineUpdates(
        previous: [TimelineEvent],
        updates: [RecentPullRequestUpdate]
    ) -> [TimelineEvent] {
        var merged = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { old, _ in old })
        let previousByID = merged
        let previousByPull = Dictionary(grouping: previous, by: \.pullRequestID)
        for update in updates {
            // A dismissed review is represented at the dismissal node while
            // retaining the original review ID/time. Prefer structural timeline
            // nodes as overlap anchors because their positions never migrate.
            let stableOffsets = update.events.compactMap { event -> Int? in
                guard case .reviewed = event.kind else {
                    return previousByID[event.id].map { $0.sourceOrder - event.sourceOrder }
                }
                return nil
            }
            let anyOffsets = update.events.compactMap { event in
                previousByID[event.id].map { $0.sourceOrder - event.sourceOrder }
            }
            let offset = stableOffsets.first ?? anyOffsets.first
                ?? ((previousByPull[update.id]?.map(\.sourceOrder).max() ?? -1) + 1)
            for event in update.events {
                merged[event.id] = TimelineEvent(
                    id: event.id,
                    pullRequestID: event.pullRequestID,
                    kind: event.kind,
                    at: event.at,
                    sourceOrder: event.sourceOrder + offset
                )
            }
        }
        return sortedTimelineEvents(Array(merged.values))
    }

    nonisolated static func sortedTimelineEvents(_ events: [TimelineEvent]) -> [TimelineEvent] {
        events.sorted { lhs, rhs in
            if lhs.at != rhs.at { return lhs.at < rhs.at }
            if lhs.pullRequestID != rhs.pullRequestID { return lhs.pullRequestID < rhs.pullRequestID }
            if lhs.sourceOrder != rhs.sourceOrder { return lhs.sourceOrder < rhs.sourceOrder }
            return lhs.id < rhs.id
        }
    }

    func refresh(
        previous: AppSnapshot?,
        configuration: ActionNotificationConfiguration = .load(),
        includeActionAuthority: Bool = true,
        exclusions: MetricRepositoryExclusions = .load()
    ) async throws -> SyncResult {
        let now = Date()
        let viewer = try await api.viewer()
        let since = now.addingTimeInterval(-30 * 24 * 3_600)
        async let recentAuthored = discoverAuthored(login: viewer.login, exclusions: exclusions, from: since, through: now)
        async let openAuthored = api.authoredOpenPullRequests()
        let discovered = try await (recentAuthored + openAuthored.filter { $0.author?.user?.id == viewer.id })
            .filter { !exclusions.excludes($0.repository.nameWithOwner) }
        let authoredNodes = Dictionary(discovered.map { ($0.id, $0) }, uniquingKeysWith: { old, new in
            old.updatedAt >= new.updatedAt ? old : new
        }).map(\.value).sorted { $0.createdAt < $1.createdAt }
        let assignedNodes = try await api.searchPullRequests(query: "is:pr is:open assignee:\(viewer.login) draft:false")

        let previousEventsByPull = Dictionary(grouping: previous?.events ?? [], by: \.pullRequestID)
        let previousPulls = Dictionary(
            (previous?.pullRequests ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { old, new in old.updatedAt >= new.updatedAt ? old : new }
        )
        var allEvents: [TimelineEvent] = []
        var pulls: [PullRequestSnapshot] = []
        for node in authoredNodes {
            let events: [TimelineEvent]
            if Self.canReuseTimeline(
                schemaVersion: previous?.metadata.timelineSchemaVersion,
                cachedUpdatedAt: previousPulls[node.id]?.updatedAt,
                currentUpdatedAt: node.updatedAt
            ),
               let cached = previousEventsByPull[node.id] {
                events = cached
            } else {
                events = try await api.timeline(pullRequestID: node.id)
            }
            allEvents.append(contentsOf: events)
            pulls.append(snapshot(from: node, events: events))
        }

        let rawHandoffs = HandoffMatcher.match(events: allEvents, viewerID: viewer.id)
        let resolvedHandoffs = HandoffResolver.resolve(handoffs: rawHandoffs, events: allEvents)
        let newEvents = Self.timelineNotificationDelta(events: allEvents, previous: previous)

        var transient: [TransientEvent] = []
        if previous?.metadata.baselineEstablished == true {
            let generated = timelineNotifications(events: newEvents, pulls: pulls, viewerID: viewer.id)
            transient.append(contentsOf: generated.transient)
        }

        let metadata = SyncMetadata(
            lastSuccessfulSync: now,
            lastNotificationSync: nil,
            lastError: nil,
            rateState: await api.rateState,
            baselineEstablished: true,
            timelineSchemaVersion: TimelineEvent.sourceSchemaVersion,
            attentionVisibilityVersion: previous?.metadata.attentionVisibilityVersion ?? 6,
            actionAuthorityVersion: 1,
            actionConfigurationRevision: previous?.metadata.actionConfigurationRevision,
            lastSuccessfulActionLabelSync: previous?.metadata.lastSuccessfulActionLabelSync,
            lastActionLabelError: previous?.metadata.lastActionLabelError,
            actionSearchDisagreementCount: previous?.metadata.actionSearchDisagreementCount
        )
        var snapshot = AppSnapshot(
            viewer: viewer,
            pullRequests: pulls,
            events: Self.sortedTimelineEvents(Dictionary(
                allEvents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
            ).map(\.value)),
            handoffs: resolvedHandoffs,
            assignedPullRequestIDs: Set(assignedNodes.filter { !$0.isDraft }.map(\.id)),
            attentionItems: previous?.attentionItems.filter { $0.kind == .actionLabels } ?? [],
            metadata: metadata
        )
        if includeActionAuthority {
            do {
                try await applyActionAuthority(to: &snapshot, previous: previous, configuration: configuration, now: now)
            } catch GitHubAPIError.unauthorized {
                throw GitHubAPIError.unauthorized
            } catch {
                preserveActionAuthority(on: &snapshot, previous: previous, configuration: configuration, error: error)
            }
        }
        try SnapshotReconciler.requireValid(snapshot, asOf: now, actionConfiguration: configuration)
        return SyncResult(snapshot: snapshot, transientEvents: transient)
    }

    func refreshAssigned(
        previous: AppSnapshot,
        now: Date = Date(),
        configuration: ActionNotificationConfiguration = .load(),
        includeActionAuthority: Bool = true
    ) async throws -> SyncResult {
        let nodes = try await api.searchPullRequests(query: "is:pr is:open assignee:\(previous.viewer.login) draft:false")
        let assignedIDs = Set(nodes.filter { !$0.isDraft }.map(\.id))
        let authoredIDs = Set(previous.pullRequests.lazy.filter { $0.authorID == previous.viewer.id }.map(\.id))
        let removedAuthoredIDs = previous.assignedPullRequestIDs.subtracting(assignedIDs).intersection(authoredIDs)

        // GitHub can publish the assignment and review-request timeline events shortly
        // after its search index reflects the assignee change. Keep recently removed PRs
        // on a short watch so the complete handoff triple is not missed. Two extra
        // passes leave time for that lag after the last moment a handoff can complete.
        let watchDuration = HandoffMatcher.matchingWindow + 2 * RefreshSchedule.passInterval
        for id in removedAuthoredIDs {
            priorityTimelineWatchUntil[id] = now.addingTimeInterval(watchDuration)
        }
        priorityTimelineWatchUntil = priorityTimelineWatchUntil.filter { $0.value >= now }

        assignedRefreshCount += 1
        let pendingIDs = Set(previous.handoffs.lazy.filter { $0.outcome == .pending }.map(\.pullRequestID))
        var timelineIDs = Set(priorityTimelineWatchUntil.keys)
        // Pending decisions do not need the assignment cadence; every other pass
        // remains responsive while keeping GraphQL traffic bounded.
        if assignedRefreshCount.isMultiple(of: 2) {
            timelineIDs.formUnion(pendingIDs)
        }

        var recentUpdates: [RecentPullRequestUpdate] = []
        var timelineError: Error?
        for ids in timelineIDs.sorted().chunked(into: Self.timelineBatchSize) {
            do {
                let batch = try await api.recentTimelines(pullRequestIDs: ids)
                recentUpdates.append(contentsOf: batch.updates)
                timelineError = timelineError ?? batch.error
            } catch GitHubAPIError.unauthorized {
                throw GitHubAPIError.unauthorized
            } catch {
                // Assignment state is independently useful and already fresh. Preserve
                // it, surface the degraded timeline sync, and retry the watched PR on
                // the next tick rather than withholding the menu-bar update.
                timelineError = error
                break
            }
        }

        let allEvents = Self.mergingTimelineUpdates(previous: previous.events, updates: recentUpdates)

        let handoffs = HandoffResolver.resolve(
            handoffs: HandoffMatcher.match(events: allEvents, viewerID: previous.viewer.id),
            events: allEvents
        )
        let stillPendingIDs = Set(handoffs.lazy.filter { $0.outcome == .pending }.map(\.pullRequestID))
        let terminalIDs = Set(recentUpdates.lazy.filter { $0.mergedAt != nil || $0.state == "CLOSED" }.map(\.id))
        // A merge commonly follows an approval within minutes. Continue the cheap,
        // targeted timeline watch after a pending review becomes decided so the
        // merged KPI and quiet merge signal do not wait for the next full sync.
        for id in pendingIDs.subtracting(stillPendingIDs).subtracting(terminalIDs) {
            priorityTimelineWatchUntil[id] = max(
                priorityTimelineWatchUntil[id] ?? .distantPast,
                now.addingTimeInterval(10 * 60)
            )
        }
        for id in terminalIDs {
            priorityTimelineWatchUntil.removeValue(forKey: id)
        }
        let newEvents = Self.timelineNotificationDelta(events: allEvents, previous: previous)
        var transient: [TransientEvent] = []
        if previous.metadata.baselineEstablished {
            let generated = timelineNotifications(
                events: newEvents,
                pulls: previous.pullRequests,
                viewerID: previous.viewer.id
            )
            transient = generated.transient
        }

        var updated = previous
        let recentByID = Dictionary(uniqueKeysWithValues: recentUpdates.map { ($0.id, $0) })
        updated.pullRequests = previous.pullRequests.map { pull in
            guard let recent = recentByID[pull.id] else { return pull }
            let state: PullRequestState = recent.mergedAt != nil
                ? .merged
                : (recent.state == "CLOSED" ? .closed : .open)
            let eligibleAt = pull.eligibleAt ?? allEvents.compactMap { event -> Date? in
                guard event.pullRequestID == pull.id, case .readyForReview = event.kind else { return nil }
                return event.at
            }.min()
            return PullRequestSnapshot(
                id: pull.id,
                repository: pull.repository,
                number: pull.number,
                title: pull.title,
                url: pull.url,
                authorID: pull.authorID,
                eligibleAt: eligibleAt,
                updatedAt: recent.updatedAt,
                isDraft: recent.isDraft,
                state: state,
                mergedAt: recent.mergedAt,
                closedAt: recent.closedAt
            )
        }
        updated.assignedPullRequestIDs = assignedIDs
        updated.events = allEvents
        updated.handoffs = handoffs
        updated.metadata.lastError = timelineError?.localizedDescription
        updated.metadata.rateState = await api.rateState
        if includeActionAuthority {
            do {
                try await applyActionAuthority(to: &updated, previous: previous, configuration: configuration, now: now)
            } catch GitHubAPIError.unauthorized {
                throw GitHubAPIError.unauthorized
            } catch {
                preserveActionAuthority(on: &updated, previous: previous, configuration: configuration, error: error)
            }
        }
        try SnapshotReconciler.requireValid(updated, asOf: now, actionConfiguration: configuration)
        return SyncResult(snapshot: updated, transientEvents: transient)
    }

    func refreshActions(
        previous: AppSnapshot,
        configuration: ActionNotificationConfiguration = .load(),
        now: Date = Date()
    ) async throws -> AppSnapshot {
        var updated = previous
        do {
            try await applyActionAuthority(to: &updated, previous: previous, configuration: configuration, now: now)
        } catch GitHubAPIError.unauthorized {
            throw GitHubAPIError.unauthorized
        } catch {
            preserveActionAuthority(on: &updated, previous: previous, configuration: configuration, error: error)
        }
        try SnapshotReconciler.requireValid(updated, asOf: now, actionConfiguration: configuration)
        return updated
    }

    func pollNotifications(previous: AppSnapshot) async throws -> (AppSnapshot, [AttentionItem]) {
        let now = Date()
        let threads = try await api.notifications(since: previous.metadata.lastNotificationSync)
        var updated = previous
        let previousRevisions = Dictionary(
            uniqueKeysWithValues: updated.attentionItems.compactMap { item in
                item.revisionID.map { (item.id, $0) }
            }
        )
        var verificationError: Error?
        for thread in threads {
            let threadID = "thread:\(thread.id)"
            do {
                guard let item = try await attentionItem(from: thread, viewer: previous.viewer) else {
                    updated.attentionItems.removeAll { $0.id == threadID && $0.isActive }
                    continue
                }
                updated.attentionItems.append(item)
            } catch GitHubAPIError.unauthorized {
                throw GitHubAPIError.unauthorized
            } catch {
                verificationError = verificationError ?? error
            }
        }
        updated.attentionItems = Self.normalizeAttention(updated.attentionItems, now: now)
        let newItems = updated.attentionItems.filter {
            $0.isUnseen && previousRevisions[$0.id] != $0.revisionID
        }
        if verificationError == nil { updated.metadata.lastNotificationSync = now }
        updated.metadata.lastError = verificationError?.localizedDescription
        updated.metadata.rateState = await api.rateState
        return (updated, newItems)
    }

    func recommendedNotificationPollInterval() async -> TimeInterval {
        await api.notificationPollInterval
    }

    static func timelineNotificationDelta(events: [TimelineEvent], previous: AppSnapshot?) -> [TimelineEvent] {
        guard let previous, previous.metadata.baselineEstablished else { return [] }
        let knownIDs = Set(previous.events.map(\.id))
        let floor = previous.metadata.lastSuccessfulSync?.addingTimeInterval(-300) ?? .distantPast
        return events.filter { !knownIDs.contains($0.id) && $0.at >= floor }
    }

    static func eligibleAt(createdAt: Date, currentIsDraft: Bool, events: [TimelineEvent]) -> Date? {
        let firstReady = events.compactMap { event -> Date? in
            if case .readyForReview = event.kind { return event.at }
            return nil
        }.min()
        let firstDraft = events.compactMap { event -> Date? in
            if case .convertedToDraft = event.kind { return event.at }
            return nil
        }.min()

        switch (firstReady, firstDraft) {
        case (nil, nil): return currentIsDraft ? nil : createdAt
        case let (ready?, nil): return ready
        case (nil, _?): return createdAt
        case let (ready?, draft?):
            if ready < draft { return ready }
            if draft < ready { return createdAt }
            return currentIsDraft ? ready : createdAt
        }
    }

    static func canReuseTimeline(
        schemaVersion: Int?,
        cachedUpdatedAt: Date?,
        currentUpdatedAt: Date
    ) -> Bool {
        schemaVersion == TimelineEvent.sourceSchemaVersion && cachedUpdatedAt == currentUpdatedAt
    }

    static func normalizeAttention(_ items: [AttentionItem], now: Date) -> [AttentionItem] {
        let cutoff = now.addingTimeInterval(-30 * 24 * 3_600)
        let eligible = items.filter { $0.isVerifiedDirectMention && $0.createdAt >= cutoff }
        let grouped = Dictionary(grouping: eligible, by: \.id)
        return grouped.values.compactMap { group -> AttentionItem? in
            guard var newest = group.max(by: { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return (lhs.revisionID ?? "") < (rhs.revisionID ?? "")
            }) else { return nil }
            let stateSource = group.sorted { lhs, rhs in
                let lhsHasState = lhs.seenRevisionID != nil || lhs.acknowledgedRevisionID != nil
                let rhsHasState = rhs.seenRevisionID != nil || rhs.acknowledgedRevisionID != nil
                if lhsHasState != rhsHasState { return lhsHasState && !rhsHasState }
                return lhs.createdAt > rhs.createdAt
            }.first
            if newest.seenRevisionID == nil { newest.seenRevisionID = stateSource?.seenRevisionID }
            if newest.acknowledgedRevisionID == nil { newest.acknowledgedRevisionID = stateSource?.acknowledgedRevisionID }
            return newest
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
    }

    private func applyActionAuthority(
        to snapshot: inout AppSnapshot,
        previous: AppSnapshot?,
        configuration: ActionNotificationConfiguration,
        now: Date
    ) async throws {
        let revision = configuration.revision
        snapshot.metadata.actionAuthorityVersion = 1
        snapshot.metadata.actionConfigurationRevision = revision
        snapshot.metadata.lastNotificationSync = nil

        guard configuration.isConfigured else {
            snapshot.attentionItems = []
            snapshot.metadata.lastSuccessfulActionLabelSync = now
            snapshot.metadata.lastActionLabelError = nil
            snapshot.metadata.actionSearchDisagreementCount = 0
            return
        }

        let priorItems = previous?.metadata.actionConfigurationRevision == revision
            ? Self.compatibleActionItems(previous?.attentionItems ?? [], configuration: configuration)
            : []
        // Search is the complete organization-wide discovery lane, but GitHub's
        // search index can lag behind a label mutation. Directly recheck a bounded
        // hot set so recently active automation PRs update on the action-label lane
        // without crawling every open PR in the organization.
        let candidateIDs = Self.actionCandidateIDs(snapshot: snapshot, priorItems: priorItems)
        let knownApplications = Dictionary(
            uniqueKeysWithValues: priorItems.compactMap { item -> (String, [String: ActionLabelApplication])? in
                guard let pullRequestID = item.pullRequestID else { return nil }
                return (
                    pullRequestID,
                    Dictionary(item.applications.map { ($0.labelID, $0) }, uniquingKeysWith: { first, _ in first })
                )
            }
        )
        let knownPullRequestUpdatedAt = Dictionary(
            uniqueKeysWithValues: priorItems.compactMap { item -> (String, Date)? in
                guard let pullRequestID = item.pullRequestID,
                      let updatedAt = item.actionSourceUpdatedAt else { return nil }
                return (pullRequestID, updatedAt)
            }
        )
        let discovery = try await api.actionPullRequests(
            configuration: configuration,
            candidateIDs: candidateIDs,
            knownApplications: knownApplications,
            knownPullRequestUpdatedAt: knownPullRequestUpdatedAt
        )
        let priorByPull = Dictionary(
            uniqueKeysWithValues: priorItems.compactMap { item in item.pullRequestID.map { ($0, item) } }
        )
        snapshot.attentionItems = discovery.pullRequests.map { pull in
            let old = priorByPull[pull.id]
            let applications = ActionAttentionMerger.mergePresentation(
                incoming: pull.applications,
                previous: old?.applications ?? []
            )
            return AttentionItem.action(
                pullRequestID: pull.id,
                title: pull.title,
                repository: pull.repository,
                number: pull.number,
                url: pull.url,
                applications: applications,
                deliveredApplicationRevision: nil,
                sourceUpdatedAt: pull.identityVerifiedAt
            )
        }
        snapshot.metadata.lastSuccessfulActionLabelSync = now
        snapshot.metadata.lastActionLabelError = nil
        snapshot.metadata.actionSearchDisagreementCount = discovery.searchDisagreementCount
        snapshot.metadata.rateState = await api.rateState
    }

    static func actionCandidateIDs(snapshot: AppSnapshot, priorItems: [AttentionItem]) -> Set<String> {
        let recentOpenAuthoredIDs = snapshot.pullRequests
            .filter { $0.state == .open }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(20)
            .map(\.id)
        return Set(priorItems.compactMap(\.pullRequestID))
            .union(snapshot.assignedPullRequestIDs)
            .union(recentOpenAuthoredIDs)
    }

    private func preserveActionAuthority(
        on snapshot: inout AppSnapshot,
        previous: AppSnapshot?,
        configuration: ActionNotificationConfiguration,
        error: Error
    ) {
        let revision = configuration.revision
        snapshot.metadata.actionAuthorityVersion = 1
        snapshot.metadata.actionConfigurationRevision = revision
        snapshot.metadata.lastActionLabelError = error.localizedDescription
        if previous?.metadata.actionConfigurationRevision == revision {
            snapshot.attentionItems = Self.compatibleActionItems(
                previous?.attentionItems ?? [],
                configuration: configuration
            )
            snapshot.metadata.lastSuccessfulActionLabelSync = previous?.metadata.lastSuccessfulActionLabelSync
            snapshot.metadata.actionSearchDisagreementCount = previous?.metadata.actionSearchDisagreementCount
        } else {
            snapshot.attentionItems = []
            snapshot.metadata.lastSuccessfulActionLabelSync = nil
            snapshot.metadata.actionSearchDisagreementCount = nil
        }
    }

    /// A cache written by an older fixed-rule build may contain a legacy rule
    /// key that no longer identifies the configured arbitrary label. Never
    /// preserve or use that fact after a failed refresh; GitHub must re-verify
    /// the current label before it becomes visible again.
    private static func compatibleActionItems(
        _ items: [AttentionItem],
        configuration: ActionNotificationConfiguration
    ) -> [AttentionItem] {
        let rulesByKey = Dictionary(
            uniqueKeysWithValues: (try? configuration.validated())?.enabledRules.map {
                ($0.id, $0.labelName.lowercased())
            } ?? []
        )
        return items.compactMap { item in
            guard item.kind == .actionLabels else { return nil }
            guard let pullRequestID = item.pullRequestID,
                  let pullRequestNumber = item.pullRequestNumber else { return nil }
            let applications = item.applications.filter {
                rulesByKey[$0.labelKey] == $0.labelName.lowercased()
            }
            guard !applications.isEmpty else { return nil }
            return AttentionItem.action(
                pullRequestID: pullRequestID,
                title: item.title,
                repository: item.repository,
                number: pullRequestNumber,
                url: item.url,
                applications: applications,
                deliveredApplicationRevision: item.deliveredApplicationRevision,
                sourceUpdatedAt: item.actionSourceUpdatedAt
            )
        }
    }

    private func discoverAuthored(
        login: String,
        exclusions: MetricRepositoryExclusions,
        from start: Date,
        through end: Date
    ) async throws -> [GitHubPullRequestNode] {
        // Search the complete backfill range first. discoverSlice recursively bisects
        // only if GitHub's 1,000-result search ceiling is actually reached, avoiding
        // ten fixed-window requests for ordinary account sizes without sacrificing
        // completeness for unusually active accounts.
        let created = try await discoverSlice(login: login, qualifier: "created", exclusions: exclusions, from: start, through: end)
        let updated = try await discoverSlice(login: login, qualifier: "updated", exclusions: exclusions, from: start, through: end)
        let nodes = created + updated
        return Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            first.updatedAt >= second.updatedAt ? first : second
        }).values.sorted { $0.createdAt < $1.createdAt }
    }

    private func discoverSlice(
        login: String,
        qualifier: String,
        exclusions: MetricRepositoryExclusions,
        from start: Date,
        through end: Date
    ) async throws -> [GitHubPullRequestNode] {
        let formatter = ISO8601DateFormatter()
        let range = "\(formatter.string(from: start))..\(formatter.string(from: end))"
        do {
            return try await api.searchPullRequests(
                query: exclusions.searchQuery("is:pr author:\(login) \(qualifier):\(range)")
            )
        } catch GitHubAPIError.incompleteDiscovery where end.timeIntervalSince(start) > 60 {
            let midpoint = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
            let first = try await discoverSlice(
                login: login, qualifier: qualifier, exclusions: exclusions, from: start, through: midpoint
            )
            let second = try await discoverSlice(
                login: login, qualifier: qualifier, exclusions: exclusions, from: midpoint, through: end
            )
            return Dictionary((first + second).map { ($0.id, $0) }, uniquingKeysWith: { old, new in
                old.updatedAt >= new.updatedAt ? old : new
            }).map(\.value)
        }
    }

    private func snapshot(from node: GitHubPullRequestNode, events: [TimelineEvent]) -> PullRequestSnapshot {
        let eligibleAt = Self.eligibleAt(createdAt: node.createdAt, currentIsDraft: node.isDraft, events: events)
        let state: PullRequestState = node.mergedAt != nil ? .merged : (node.state == "CLOSED" ? .closed : .open)
        return PullRequestSnapshot(
            id: node.id,
            repository: node.repository.nameWithOwner,
            number: node.number,
            title: node.title,
            url: node.url,
            authorID: node.author?.user?.id ?? "unknown",
            eligibleAt: eligibleAt,
            updatedAt: node.updatedAt,
            isDraft: node.isDraft,
            state: state,
            mergedAt: node.mergedAt,
            closedAt: node.closedAt
        )
    }

    private func timelineNotifications(
        events: [TimelineEvent],
        pulls: [PullRequestSnapshot],
        viewerID: String
    ) -> (attention: [AttentionItem], transient: [TransientEvent]) {
        let pullsByID = Dictionary(pulls.map { ($0.id, $0) }, uniquingKeysWith: { old, new in
            old.updatedAt >= new.updatedAt ? old : new
        })
        let attention: [AttentionItem] = []
        var transient: [TransientEvent] = []
        for event in events {
            guard let pull = pullsByID[event.pullRequestID], pull.authorID == viewerID else { continue }
            switch event.kind {
            case let .reviewed(_, state) where state == .changesRequested:
                continue
            case let .reviewed(_, state) where state == .approved:
                transient.append(TransientEvent(id: event.id, kind: .approved, title: pull.title, url: pull.url))
            case .merged:
                transient.append(TransientEvent(id: event.id, kind: .merged, title: pull.title, url: pull.url))
            default:
                continue
            }
        }
        return (attention, transient)
    }

    private func attentionItem(
        from thread: GitHubNotificationThread,
        viewer: GitHubUser
    ) async throws -> AttentionItem? {
        guard thread.unread,
              thread.reason == "mention",
              thread.subject.type == "PullRequest" else { return nil }
        let candidates = try await api.mentionContents(thread: thread)
            .filter { content in
                content.authorLogin?.caseInsensitiveCompare(viewer.login) != .orderedSame
                    && DirectMentionMatcher.containsDirectMention(in: content.body, login: viewer.login)
            }
        guard let mention = candidates.max(by: { lhs, rhs in
            if lhs.occurredAt != rhs.occurredAt { return lhs.occurredAt < rhs.occurredAt }
            return lhs.revisionID < rhs.revisionID
        }) else { return nil }
        return makeThreadAttention(
            thread,
            revisionID: mention.revisionID,
            createdAt: mention.occurredAt
        )
    }

    private func makeThreadAttention(
        _ thread: GitHubNotificationThread,
        revisionID: String,
        createdAt: Date
    ) -> AttentionItem? {
        guard let apiURL = thread.subject.url,
              let number = Int(apiURL.lastPathComponent) else { return nil }
        let url = thread.repository.htmlURL.appending(path: "pull/\(number)")
        return AttentionItem(
            id: "thread:\(thread.id)",
            kind: .mention,
            level: .loud,
            title: thread.subject.title,
            repository: thread.repository.fullName,
            url: url,
            createdAt: createdAt,
            revisionID: revisionID,
            verificationVersion: AttentionItem.directMentionVerificationVersion
        )
    }
}
