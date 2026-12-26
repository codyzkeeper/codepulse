import XCTest
@testable import Codepulse

final class ActionNotificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testConfigurationRejectsUnsafeInputsAndBuildsQuotedSearches() throws {
        var configuration = ActionNotificationConfiguration.blank
        configuration.organization = "keeper-dating"
        configuration.rules = [ActionLabelRuleConfiguration(labelName: "owner: decide")]

        XCTAssertNoThrow(try configuration.validated())
        let query = try configuration.searchQuery(labels: [configuration.rules[0].labelName])
        XCTAssertEqual(query, "org:Keeper-Dating is:pr is:open label:\"owner: decide\"")
        XCTAssertFalse(query.contains(#"\""#), "GitHub search quotes must not contain literal escape slashes")

        configuration.rules = [ActionLabelRuleConfiguration(labelName: "owner: \"decide\" \\\\ now")]
        XCTAssertNoThrow(try configuration.validated())
        let escapedQuery = try configuration.searchQuery(labels: [configuration.rules[0].labelName])
        XCTAssertTrue(escapedQuery.contains(#"owner: \"decide\""#))
        XCTAssertTrue(escapedQuery.contains(#"\\\\ now"#))

        configuration.organization = "Bad Organization\norg:other"
        XCTAssertThrowsError(try configuration.validated())
    }

    func testLabelsShareOneSearchInPriorityOrder() throws {
        var configuration = configured()
        configuration.rules = ["owner: decide", "ready, set", "bug"].map { ActionLabelRuleConfiguration(labelName: $0) }

        let groups = try configuration.searchLabelGroups()

        XCTAssertEqual(groups, [["owner: decide", "ready, set", "bug"]])
        XCTAssertTrue(try configuration.searchQuery(labels: groups[0])
            .hasSuffix(#" is:pr is:open label:"owner: decide","ready, set","bug""#))
    }

    func testManyLabelsSplitIntoSearchesWithinTheLengthLimitWithoutLosingAny() throws {
        var configuration = configured()
        let labels = (1...40).map { "owner: configured label number \($0)" }
            + [String(repeating: "x", count: 100), String(repeating: "é", count: 100)]
        configuration.rules = labels.map { ActionLabelRuleConfiguration(labelName: $0) }

        let groups = try configuration.searchLabelGroups()

        XCTAssertEqual(groups.flatMap { $0 }, labels)
        XCTAssertLessThan(groups.count, 12)
        for group in groups {
            XCTAssertLessThanOrEqual(try configuration.searchQuery(labels: group).count, 256)
        }
    }

    func testLabelsThatNeedEscapingAreSearchedAlone() throws {
        var configuration = configured()
        configuration.rules = ["first", #"say "go""#, #"back\slash"#, "last"]
            .map { ActionLabelRuleConfiguration(labelName: $0) }

        XCTAssertEqual(
            try configuration.searchLabelGroups(),
            [["first", "last"], [#"say "go""#], [#"back\slash"#]]
        )
    }

    func testConfigurationPersistsAtomicallyAndRevisionIsCanonical() throws {
        let suiteName = "ActionNotificationTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        var value = configured()
        value.rules.append(ActionLabelRuleConfiguration(labelName: "review needed", notificationLevel: .persistent))
        var reordered = value
        reordered.rules.reverse()

        try value.save(defaults: suite)

        let loaded = ActionNotificationConfiguration.load(defaults: suite)
        XCTAssertEqual(loaded, try value.validated())
        XCTAssertEqual(loaded.rules.map(\.id), value.rules.map(\.id))
        XCTAssertEqual(reordered.revision, value.revision)
        XCTAssertEqual(try reordered.validated().rules.map(\.id), reordered.rules.map(\.id))
        XCTAssertTrue(ActionNotificationConfiguration.blank.organization.isEmpty)
        XCTAssertTrue(ActionNotificationConfiguration.blank.rules.isEmpty)
    }

    func testLabelPriorityReorderHandlesBeforeAfterAndNoOpDestinations() {
        let rules = [
            ActionLabelRuleConfiguration(labelName: "first"),
            ActionLabelRuleConfiguration(labelName: "second"),
            ActionLabelRuleConfiguration(labelName: "third")
        ]

        XCTAssertEqual(
            LabelPriorityList.reordered(rules, from: 0, to: 3).map(\.labelName),
            ["second", "third", "first"]
        )
        XCTAssertEqual(
            LabelPriorityList.reordered(rules, from: 2, to: 0).map(\.labelName),
            ["third", "first", "second"]
        )
        XCTAssertEqual(
            LabelPriorityList.reordered(rules, from: 1, to: 1).map(\.labelName),
            rules.map(\.labelName)
        )
        XCTAssertEqual(
            LabelPriorityList.reordered(rules, from: 99, to: 0).map(\.labelName),
            rules.map(\.labelName)
        )
    }

    func testLegacyThreeRuleConfigurationMigratesWithoutAddingPersonalDefaults() throws {
        let suiteName = "ActionNotificationTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let legacy: [String: Any] = [
            "schemaVersion": 1,
            "organization": "Keeper-Dating",
            "rules": [
                ["id": "decide", "labelName": "owner: decide", "isEnabled": true],
                ["id": "invokeR2", "labelName": "owner: invoke", "isEnabled": true],
                ["id": "assignReviewer", "labelName": "owner: assign", "isEnabled": true]
            ]
        ]
        suite.set(try JSONSerialization.data(withJSONObject: legacy), forKey: ActionNotificationConfiguration.storageKey)

        let migrated = ActionNotificationConfiguration.load(defaults: suite)

        XCTAssertEqual(migrated.schemaVersion, ActionNotificationConfiguration.schemaVersion)
        XCTAssertEqual(migrated.rules.map(\.labelName), ["owner: decide", "owner: invoke", "owner: assign"])
        XCTAssertTrue(migrated.rules.allSatisfy { $0.notificationLevel == .persistent })
        XCTAssertTrue(migrated.isConfigured)
    }

    func testMalformedLegacyConfigurationFailsClosed() throws {
        let suiteName = "ActionNotificationTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let malformed: [String: Any] = [
            "schemaVersion": 1,
            "organization": "Keeper-Dating",
            "rules": ["not": "an array"]
        ]
        suite.set(try JSONSerialization.data(withJSONObject: malformed), forKey: ActionNotificationConfiguration.storageKey)

        XCTAssertEqual(ActionNotificationConfiguration.load(defaults: suite), .blank)
    }

    func testMergeableRuleHasLowestPriorityAndBuildsAQuotedSearch() throws {
        var configuration = ActionNotificationConfiguration.blank
        configuration.organization = "Keeper-Dating"
        configuration.rules = [ActionLabelRuleConfiguration(labelName: "owner: mergeable")]

        XCTAssertEqual(NotificationLevel.persistent.priority, 1)
        XCTAssertEqual(
            try configuration.searchQuery(labels: [configuration.rules[0].labelName]),
            "org:Keeper-Dating is:pr is:open label:\"owner: mergeable\""
        )
    }

    func testArbitraryLabelsAreCaseInsensitiveAndDuplicateNamesAreRejected() throws {
        var configuration = ActionNotificationConfiguration(
            schemaVersion: ActionNotificationConfiguration.schemaVersion,
            organization: "Keeper-Dating",
            rules: [
                ActionLabelRuleConfiguration(labelName: "Deploy", notificationLevel: .loud),
                ActionLabelRuleConfiguration(labelName: "review", notificationLevel: .quiet)
            ]
        )
        let validated = try configuration.validated()
        XCTAssertEqual(validated.rules.map(\.id), ["deploy", "review"])
        XCTAssertEqual(validated.rules.first?.notificationLevel, .loud)

        configuration.rules.append(ActionLabelRuleConfiguration(labelName: "DEPLOY"))
        XCTAssertThrowsError(try configuration.validated()) { error in
            XCTAssertEqual(error as? ActionConfigurationError, .invalidRules)
        }
    }

    func testActionRowsAggregateApplicationsAndPrioritizeUnseenColor() {
        let green = application(rule: .assignReviewer, event: "green", color: "0E8A16")
        let yellow = application(rule: .invokeR2, event: "yellow", color: "FBCA04")
        let red = application(rule: .decide, event: "red", color: "B60205")
        let item = AttentionItem.action(
            pullRequestID: "PR_1",
            title: "A pull request",
            repository: "org/repo",
            number: 27,
            url: URL(string: "https://github.com/org/repo/pull/27")!,
            applications: [green, yellow, red]
        )

        XCTAssertEqual(item.applications.count, 3)
        XCTAssertEqual(item.highestPriorityUnseenApplication?.labelEventID, "red")
        XCTAssertEqual(item.highestPriorityUnseenApplication?.colorHex, "B60205")
        XCTAssertTrue(item.isActive)
        XCTAssertTrue(item.isUnseen)
    }

    func testAttentionFeedKeepsLegacyKindsAndLoudRetainsPersistentSurfaces() {
        let quietAction = AttentionItem.action(
            pullRequestID: "quiet", title: "Quiet", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [application(rule: .decide, event: "quiet", color: "B60205", level: .quiet)]
        )
        let loudAction = AttentionItem.action(
            pullRequestID: "loud", title: "Loud", repository: "org/repo", number: 2,
            url: URL(string: "https://github.com/org/repo/pull/2")!,
            applications: [application(rule: .decide, event: "loud", color: "B60205", level: .loud)]
        )
        let persistentAction = AttentionItem.action(
            pullRequestID: "persistent", title: "Persistent", repository: "org/repo", number: 2,
            url: URL(string: "https://github.com/org/repo/pull/2")!,
            applications: [application(rule: .decide, event: "persistent", color: "B60205", level: .persistent)]
        )
        let mention = AttentionItem(
            id: "mention", kind: .mention, level: .quiet, title: "Mention", repository: "org/repo",
            url: URL(string: "https://github.com/org/repo/pull/3")!, createdAt: now,
            revisionID: "mention-revision", verificationVersion: AttentionItem.directMentionVerificationVersion,
            pullRequestID: "mention", pullRequestNumber: 3
        )

        XCTAssertFalse(AppModel.isVisibleInAttentionFeed(quietAction))
        XCTAssertTrue(AppModel.isVisibleInAttentionFeed(loudAction))
        XCTAssertTrue(AppModel.isVisibleInAttentionFeed(persistentAction))
        XCTAssertTrue(AppModel.isVisibleInAttentionFeed(mention))
        XCTAssertFalse(AppModel.hasPersistentAttention(quietAction))
        XCTAssertTrue(AppModel.hasPersistentAttention(loudAction))
        XCTAssertTrue(AppModel.hasPersistentAttention(persistentAction))
        XCTAssertFalse(AppModel.hasPersistentAttention(mention))
        XCTAssertFalse(AppModel.hasUnseenAttention(quietAction))
        XCTAssertTrue(AppModel.hasUnseenAttention(loudAction))
        XCTAssertTrue(AppModel.hasUnseenAttention(persistentAction))
        XCTAssertTrue(AppModel.hasUnseenAttention(mention))
    }

    func testPersistentMenuBarIndicatorRemainsAfterActionRowIsSeen() {
        var seenPersistent = application(rule: .decide, event: "persistent", color: "B60205", level: .persistent)
        seenPersistent.seenAt = now
        let item = AttentionItem.action(
            pullRequestID: "persistent-seen", title: "Seen but still labeled", repository: "org/repo", number: 27,
            url: URL(string: "https://github.com/org/repo/pull/27")!, applications: [seenPersistent]
        )

        XCTAssertFalse(AppModel.hasUnseenAttention(item))
        XCTAssertTrue(AppModel.hasPersistentAttention(item))
        let rules = [ActionLabelRuleConfiguration(labelName: "decide")]
        XCTAssertEqual(
            AppModel.highestPriorityPersistentApplication(in: [item], rules: rules)?.labelEventID,
            "persistent"
        )
    }

    func testPersistentMenuBarIndicatorClearsWhenGitHubLabelIsRemoved() {
        let item = AttentionItem.action(
            pullRequestID: "removed", title: "No longer labeled", repository: "org/repo", number: 28,
            url: URL(string: "https://github.com/org/repo/pull/28")!, applications: []
        )

        XCTAssertFalse(AppModel.hasPersistentAttention(item))
        XCTAssertNil(AppModel.highestPriorityPersistentApplication(in: [item], rules: []))
    }

    func testMenuBarDotUsesConfiguredLabelOrderAndFallsBackAfterRemoval() {
        let green = AttentionItem.action(
            pullRequestID: "green-pr", title: "Green", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [application(
                rule: .mergeable, event: "green-event", color: "0E8A16",
                labelName: "cody: green", level: .persistent
            )]
        )
        let orange = AttentionItem.action(
            pullRequestID: "orange-pr", title: "Orange", repository: "org/repo", number: 2,
            url: URL(string: "https://github.com/org/repo/pull/2")!,
            applications: [application(
                rule: .mergeable, event: "orange-event", color: "D93F0B",
                labelName: "cody: orange", level: .persistent
            )]
        )
        let greenFirst = [
            ActionLabelRuleConfiguration(labelName: "cody: green"),
            ActionLabelRuleConfiguration(labelName: "cody: orange")
        ]

        XCTAssertEqual(
            AppModel.highestPriorityPersistentApplication(in: [orange, green], rules: greenFirst)?.labelName,
            "cody: green"
        )

        let orangeFirst = greenFirst.reversed()
        XCTAssertEqual(
            AppModel.highestPriorityPersistentApplication(in: [orange, green], rules: Array(orangeFirst))?.labelName,
            "cody: orange"
        )
        XCTAssertEqual(
            AppModel.highestPriorityPersistentApplication(in: [orange], rules: greenFirst)?.labelName,
            "cody: orange"
        )
    }

    func testMenuBarDotIgnoresPersistentFactsForUnconfiguredLabels() {
        let stale = AttentionItem.action(
            pullRequestID: "stale-pr", title: "Stale", repository: "org/repo", number: 3,
            url: URL(string: "https://github.com/org/repo/pull/3")!,
            applications: [application(
                rule: .decide, event: "stale-event", color: "B60205",
                labelName: "cody: removed", level: .persistent
            )]
        )

        XCTAssertNil(AppModel.highestPriorityPersistentApplication(
            in: [stale],
            rules: [ActionLabelRuleConfiguration(labelName: "cody: configured")]
        ))
    }

    @MainActor
    func testReorderingConfigurationPreservesExistingActionRows() throws {
        let configuration = ActionNotificationConfiguration(
            schemaVersion: ActionNotificationConfiguration.schemaVersion,
            organization: "Keeper-Dating",
            rules: [
                ActionLabelRuleConfiguration(labelName: "cody: green"),
                ActionLabelRuleConfiguration(labelName: "cody: orange")
            ]
        )
        let store = try SnapshotStore(inMemory: true)
        let model = AppModel(snapshotStore: store, actionConfiguration: configuration)
        let item = AttentionItem.action(
            pullRequestID: "reorder-pr", title: "Reorder", repository: "org/repo", number: 4,
            url: URL(string: "https://github.com/org/repo/pull/4")!,
            applications: [application(
                rule: .mergeable, event: "reorder-event", color: "0E8A16",
                labelName: "cody: green", level: .persistent
            )]
        )
        model.snapshot = emptySnapshot(actionItems: [item])
        model.snapshot?.metadata.actionConfigurationRevision = configuration.revision

        var reordered = configuration
        reordered.rules.reverse()
        try model.saveActionConfiguration(reordered)

        XCTAssertEqual(model.snapshot?.attentionItems.map(\.id), [item.id])
        XCTAssertEqual(model.actionConfiguration.rules.map(\.id), reordered.rules.map(\.id))
    }

    func testPresentationStateOnlyCarriesAcrossIdenticalEventIDs() {
        var old = application(rule: .assignReviewer, event: "old", color: "0E8A16")
        old.seenAt = now
        old.dismissedAt = now
        old.deliveredAt = now
        let reapplied = application(rule: .assignReviewer, event: "new", color: "0E8A16")

        let merged = ActionAttentionMerger.mergePresentation(
            incoming: [reapplied],
            previous: [old]
        )

        XCTAssertNil(merged[0].seenAt)
        XCTAssertNil(merged[0].dismissedAt)
        XCTAssertNil(merged[0].deliveredAt)
    }

    func testCurrentGitHubColorReplacesCachedColorWithoutRedelivering() {
        var cached = application(rule: .mergeable, event: "same", color: "0E8A16")
        cached.seenAt = now
        cached.deliveredAt = now
        let refreshed = application(rule: .mergeable, event: "same", color: "0052CC")

        let merged = ActionAttentionMerger.mergePresentation(incoming: [refreshed], previous: [cached])

        XCTAssertEqual(merged[0].colorHex, "0052CC")
        XCTAssertEqual(merged[0].seenAt, now)
        XCTAssertEqual(merged[0].deliveredAt, now)
    }

    func testOpenAllPlanKeepsDisplayOrderAndDeduplicatesPullRequestURLs() {
        let first = actionItem(id: "PR_1", number: 1)
        let duplicate = AttentionItem.action(
            pullRequestID: "PR_1-duplicate", title: "PR", repository: "Org/repo", number: 1,
            url: URL(string: "https://github.com/org/REPO/pull/1/")!,
            applications: [application(rule: .mergeable, event: "duplicate", color: "0052CC")]
        )
        let second = actionItem(id: "PR_2", number: 2)

        XCTAssertEqual(
            AttentionBrowserPlan.urls(for: [first, duplicate, second]),
            [
                URL(string: "https://github.com/Org/repo/pull/1")!,
                URL(string: "https://github.com/Org/repo/pull/2")!
            ]
        )
    }

    func testOpenAllPlanRejectsInactiveAndUnsafeRows() {
        let active = actionItem(id: "PR_1", number: 1)
        var inactive = actionItem(id: "PR_2", number: 2)
        inactive.actionApplications = []
        let unsafe = AttentionItem.action(
            pullRequestID: "PR_3", title: "Unsafe", repository: "Org/repo", number: 3,
            url: URL(string: "https://example.com/Org/repo/pull/3")!,
            applications: [application(rule: .mergeable, event: "unsafe", color: "0052CC")]
        )

        XCTAssertEqual(AttentionBrowserPlan.urls(for: [inactive, unsafe, active]), [active.url])
    }

    func testOpenAllAcknowledgementOnlyMarksCapturedRevisionsSeen() throws {
        let original = actionItem(id: "PR_1", number: 1)
        let unchanged = actionItem(id: "PR_2", number: 2)
        let targets = AttentionBrowserPlan.targets(for: [original, unchanged])
        let revised = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "Org/repo", number: 1,
            url: original.url,
            applications: [application(
                rule: .decide, event: "replacement", color: "B60205", labelName: "action needed"
            )]
        )
        let newlyArrived = actionItem(id: "PR_3", number: 3)

        let mutation = AttentionAcknowledgementPlan.markingSeen(
            targets: targets,
            in: [revised, unchanged, newlyArrived],
            at: now
        )

        XCTAssertEqual(mutation.markedItemIDs, [unchanged.id])
        XCTAssertTrue(try XCTUnwrap(mutation.items.first { $0.id == revised.id }).isUnseen)
        XCTAssertFalse(try XCTUnwrap(mutation.items.first { $0.id == unchanged.id }).isUnseen)
        XCTAssertTrue(try XCTUnwrap(mutation.items.first { $0.id == newlyArrived.id }).isUnseen)
    }

    func testPullRequestURLValidatorRejectsCredentialsQueriesFragmentsAndLookalikePaths() {
        let unsafe = [
            "https://user@github.com/Org/repo/pull/3",
            "https://github.com:444/Org/repo/pull/3",
            "https://github.com/Org/repo/pull/3?diff=split",
            "https://github.com/Org/repo/pull/3#discussion",
            "https://github.com/Org/repo/issues/3",
            "https://github.com.evil.example/Org/repo/pull/3"
        ].compactMap(URL.init(string:))

        XCTAssertEqual(unsafe.count, 6)
        XCTAssertTrue(unsafe.allSatisfy { !GitHubPullRequestURL.isSafe($0) })
        XCTAssertTrue(GitHubPullRequestURL.isSafe(URL(string: "https://github.com/Org/repo/pull/3")!))
    }

    func testRemovingOneLabelDoesNotRedeliverAnExistingApplication() {
        var retained = application(rule: .assignReviewer, event: "green", color: "0E8A16")
        retained.deliveredAt = now
        var removed = application(rule: .decide, event: "red", color: "B60205")
        removed.deliveredAt = now

        let merged = ActionAttentionMerger.mergePresentation(
            incoming: [application(rule: .assignReviewer, event: "green", color: "0E8A16")],
            previous: [retained, removed]
        )
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!, applications: merged
        )

        XCTAssertFalse(item.hasUndeliveredApplication)
    }

    func testNewApplicationDeliversEvenWhenExistingLabelWasAlreadyDelivered() {
        var existing = application(rule: .decide, event: "red", color: "B60205")
        existing.deliveredAt = now
        let new = application(rule: .assignReviewer, event: "green", color: "0E8A16")
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!, applications: [existing, new]
        )

        XCTAssertEqual(item.highestPriorityUndeliveredApplication?.labelEventID, "green")
        XCTAssertTrue(item.markingUndeliveredApplicationsDelivered(at: now)
            .applications.allSatisfy { $0.deliveredAt != nil })
    }

    func testFastActionCandidatesIncludePriorAssignedAndOnlyTwentyMostRecentAuthoredPRs() {
        var snapshot = emptySnapshot(actionItems: [])
        snapshot.assignedPullRequestIDs = ["assigned"]
        snapshot.pullRequests = (0..<25).map { index in
            PullRequestSnapshot(
                id: "authored-\(index)", repository: "Org/repo", number: index + 1,
                title: "PR \(index)", url: URL(string: "https://github.com/Org/repo/pull/\(index + 1)")!,
                authorID: "me", eligibleAt: now.addingTimeInterval(-1_000),
                updatedAt: now.addingTimeInterval(TimeInterval(-index)), isDraft: false,
                state: .open, mergedAt: nil, closedAt: nil
            )
        }

        let candidates = SyncCoordinator.actionCandidateIDs(
            snapshot: snapshot,
            priorItems: [actionItem()]
        )

        XCTAssertTrue(candidates.contains("assigned"))
        XCTAssertTrue(candidates.contains("PR_1"))
        XCTAssertTrue(candidates.contains("authored-0"))
        XCTAssertTrue(candidates.contains("authored-19"))
        XCTAssertFalse(candidates.contains("authored-20"))
        XCTAssertEqual(candidates.count, 22)
    }

    func testSystemNotificationIdentifierIsStableAccountScopedAndOpaque() {
        let first = ActionNotificationIdentifier.value(accountID: "account-a", pullRequestID: "PR_1")
        XCTAssertEqual(first, ActionNotificationIdentifier.value(accountID: "account-a", pullRequestID: "PR_1"))
        XCTAssertNotEqual(first, ActionNotificationIdentifier.value(accountID: "account-b", pullRequestID: "PR_1"))
        XCTAssertTrue(first.hasPrefix("pr-throughput.action."))
        XCTAssertFalse(first.contains("account-a"))
        XCTAssertFalse(first.contains("PR_1"))
    }

    func testViewingActionRowMarksItSeenButKeepsItActiveWhileLabelExists() {
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [application(rule: .decide, event: "one", color: "B60205")]
        )

        let result = item.markingSeen(revision: item.revisionID!, at: now)

        XCTAssertTrue(result.didMutate)
        XCTAssertTrue(result.item.isActive)
        XCTAssertFalse(result.item.isUnseen)
        XCTAssertEqual(result.item.applications.count, 1)
    }

    func testLegacyDismissedApplicationRemainsVisibleButSeen() {
        var legacy = application(rule: .decide, event: "one", color: "B60205")
        legacy.seenAt = now
        legacy.dismissedAt = now
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!, applications: [legacy]
        )

        XCTAssertTrue(item.isActive)
        XCTAssertFalse(item.isUnseen)
        XCTAssertEqual(item.highestPriorityActiveApplication?.labelEventID, "one")
    }

    func testStaleRevisionCannotMarkNewApplicationSeen() {
        let first = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [application(rule: .assignReviewer, event: "one", color: "0E8A16")]
        )
        let second = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: first.applications + [application(rule: .decide, event: "two", color: "B60205")]
        )

        XCTAssertNotEqual(first.revisionID, second.revisionID)
        XCTAssertFalse(second.markingSeen(revision: first.revisionID!, at: now).didMutate)
        XCTAssertTrue(second.markingSeen(revision: second.revisionID!, at: now).didMutate)
    }

    func testReconcilerRejectsDuplicateApplicationIDsAndBadColors() {
        let duplicate = application(rule: .decide, event: "same", color: "NOTHEX")
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [duplicate, duplicate]
        )
        let snapshot = AppSnapshot(
            viewer: GitHubUser(id: "me", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: [item], metadata: .empty
        )

        let issues = SnapshotReconciler.validate(snapshot).issues.joined(separator: " ")
        XCTAssertTrue(issues.contains("duplicate action-label application"))
        XCTAssertTrue(issues.contains("invalid label color"))
    }

    func testReconcilerRejectsApplicationsOutsideActiveConfiguration() {
        let item = AttentionItem.action(
            pullRequestID: "PR_1", title: "PR", repository: "org/repo", number: 1,
            url: URL(string: "https://github.com/org/repo/pull/1")!,
            applications: [application(rule: .decide, event: "event", color: "B60205", labelName: "not configured")]
        )
        var snapshot = emptySnapshot(actionItems: [item])
        let configuration = configured()
        snapshot.metadata.actionAuthorityVersion = 1
        snapshot.metadata.actionConfigurationRevision = configuration.revision

        let issues = SnapshotReconciler.validate(
            snapshot,
            actionConfiguration: configuration
        ).issues.joined(separator: " ")

        XCTAssertTrue(issues.contains("does not match the active configuration"))
    }

    func testFailedActionDiscoveryPreservesPriorVerifiedFacts() async throws {
        let configuration = configured()
        var previous = emptySnapshot(actionItems: [actionItem()])
        previous.metadata.actionAuthorityVersion = 1
        previous.metadata.actionConfigurationRevision = configuration.revision
        previous.metadata.lastSuccessfulActionLabelSync = now
        var request = 0
        StubURLProtocol.handler = { urlRequest in
            request += 1
            if request == 1 {
                return Self.graphQLResponse(urlRequest, #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#)
            }
            return (
                HTTPURLResponse(url: urlRequest.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                Data(#"{"message":"temporary"}"#.utf8)
            )
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: stubSession()))

        let result = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: configuration)

        XCTAssertEqual(result.snapshot.attentionItems.map(\.id), ["action:PR_1"])
        XCTAssertEqual(result.snapshot.metadata.lastSuccessfulActionLabelSync, now)
        XCTAssertNotNil(result.snapshot.metadata.lastActionLabelError)
    }

    func testSuccessfulEmptyDirectStateRemovesPriorFacts() async throws {
        let configuration = configured()
        var previous = emptySnapshot(actionItems: [actionItem()])
        previous.metadata.actionAuthorityVersion = 1
        previous.metadata.actionConfigurationRevision = configuration.revision
        previous.metadata.lastSuccessfulActionLabelSync = now.addingTimeInterval(-60)
        var request = 0
        StubURLProtocol.handler = { urlRequest in
            request += 1
            switch request {
            case 1, 2:
                return Self.graphQLResponse(urlRequest, #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#)
            default:
                return Self.graphQLResponse(urlRequest, #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"PR","url":"https://github.com/Org/repo/pull/1","updatedAt":"2027-01-15T08:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Org/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]},"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}]}}"#)
            }
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: stubSession()))

        let result = try await coordinator.refreshAssigned(previous: previous, now: now, configuration: configuration)

        XCTAssertTrue(result.snapshot.attentionItems.isEmpty)
        XCTAssertEqual(result.snapshot.metadata.lastSuccessfulActionLabelSync, now)
        XCTAssertNil(result.snapshot.metadata.lastActionLabelError)
    }

    func testAssignedRefreshCanPreserveIndependentActionAuthority() async throws {
        let configuration = configured()
        var previous = emptySnapshot(actionItems: [actionItem()])
        previous.metadata.actionAuthorityVersion = 1
        previous.metadata.actionConfigurationRevision = configuration.revision
        previous.metadata.lastSuccessfulActionLabelSync = now
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            return Self.graphQLResponse(
                request,
                #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
            )
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: stubSession()))

        let result = try await coordinator.refreshAssigned(
            previous: previous,
            now: now.addingTimeInterval(15),
            configuration: configuration,
            includeActionAuthority: false
        )

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(result.snapshot.attentionItems.map(\.id), ["action:PR_1"])
        XCTAssertEqual(result.snapshot.metadata.lastSuccessfulActionLabelSync, now)
    }

    func testIndependentActionRefreshRemovesStaleLabelFacts() async throws {
        let configuration = configured()
        var previous = emptySnapshot(actionItems: [actionItem()])
        previous.metadata.actionAuthorityVersion = 1
        previous.metadata.actionConfigurationRevision = configuration.revision
        previous.metadata.lastSuccessfulActionLabelSync = now.addingTimeInterval(-60)
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            let payload = requestCount == 1
                ? #"{"data":{"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}"#
                : #"{"data":{"nodes":[{"id":"PR_1","number":1,"title":"PR","url":"https://github.com/Org/repo/pull/1","updatedAt":"2027-01-15T08:00:00Z","state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"Org/repo"},"labels":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]},"timelineItems":{"pageInfo":{"hasNextPage":false,"endCursor":null,"hasPreviousPage":false,"startCursor":null},"nodes":[]}}]}}"#
            return Self.graphQLResponse(request, payload)
        }
        let coordinator = SyncCoordinator(api: GitHubAPI(token: "test", session: stubSession()))
        let refreshedAt = now.addingTimeInterval(15)

        let result = try await coordinator.refreshActions(
            previous: previous,
            configuration: configuration,
            now: refreshedAt
        )

        XCTAssertEqual(requestCount, 2)
        XCTAssertTrue(result.attentionItems.isEmpty)
        XCTAssertEqual(result.metadata.lastSuccessfulActionLabelSync, refreshedAt)
    }

    func testSlowerGeneralSyncCannotResurrectLabelRemovedByNewerActionSync() {
        var staleIncoming = emptySnapshot(actionItems: [actionItem()])
        staleIncoming.metadata.lastSuccessfulActionLabelSync = now
        var current = emptySnapshot(actionItems: [])
        current.metadata.lastSuccessfulActionLabelSync = now.addingTimeInterval(15)

        let merged = AppModel.mergeLocalPresentation(into: staleIncoming, current: current)

        XCTAssertTrue(merged.attentionItems.isEmpty)
        XCTAssertEqual(merged.metadata.lastSuccessfulActionLabelSync, now.addingTimeInterval(15))
    }

    func testSlowerGeneralSyncCannotHideLabelAddedByNewerActionSync() {
        var staleIncoming = emptySnapshot(actionItems: [])
        staleIncoming.metadata.lastSuccessfulActionLabelSync = now
        var current = emptySnapshot(actionItems: [actionItem()])
        current.metadata.lastSuccessfulActionLabelSync = now.addingTimeInterval(15)

        let merged = AppModel.mergeLocalPresentation(into: staleIncoming, current: current)

        XCTAssertEqual(merged.attentionItems.map(\.id), ["action:PR_1"])
        XCTAssertEqual(merged.metadata.lastSuccessfulActionLabelSync, now.addingTimeInterval(15))
    }

    private func application(
        rule: ActionRuleID,
        event: String,
        color: String,
        labelName: String? = nil,
        level: NotificationLevel? = nil
    ) -> ActionLabelApplication {
        let resolvedLevel = level ?? {
            switch rule {
            case .decide: .loud
            case .invokeR2: .persistent
            case .assignReviewer, .mergeable: .quiet
            }
        }()
        let resolvedLabelName = labelName ?? rule.rawValue
        return ActionLabelApplication(
            pullRequestID: "PR_1", labelKey: resolvedLabelName, labelID: "label-\(rule.rawValue)",
            labelEventID: event, labelName: resolvedLabelName, colorHex: color,
            notificationLevel: resolvedLevel, appliedAt: now, seenAt: nil, dismissedAt: nil
        )
    }

    private func configured() -> ActionNotificationConfiguration {
        ActionNotificationConfiguration(
            schemaVersion: ActionNotificationConfiguration.schemaVersion, organization: "Keeper-Dating",
            rules: [
                ActionLabelRuleConfiguration(labelName: "action needed", notificationLevel: .persistent)
            ]
        )
    }

    private func actionItem() -> AttentionItem {
        actionItem(id: "PR_1", number: 1)
    }

    private func actionItem(id: String, number: Int) -> AttentionItem {
        AttentionItem.action(
            pullRequestID: id, title: "PR", repository: "Org/repo", number: number,
            url: URL(string: "https://github.com/Org/repo/pull/\(number)")!,
            applications: [application(
                rule: .decide, event: "event", color: "B60205", labelName: "action needed"
            )]
        )
    }

    private func emptySnapshot(actionItems: [AttentionItem]) -> AppSnapshot {
        AppSnapshot(
            viewer: GitHubUser(id: "me", login: "me", kind: .user),
            pullRequests: [], events: [], handoffs: [], assignedPullRequestIDs: [],
            attentionItems: actionItems,
            metadata: SyncMetadata(
                lastSuccessfulSync: now, lastNotificationSync: nil, lastError: nil,
                rateState: GitHubRateState(remaining: nil, resetAt: nil), baselineEstablished: true
            )
        )
    }

    private func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func graphQLResponse(_ request: URLRequest, _ payload: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
    }
}
