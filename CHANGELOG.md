# Changelog

## 0.5.2 — 2026-12-26

- Cut background GitHub API use so Codepulse no longer crowds out other tools signed in as the same user, which share one hourly count of GraphQL points.
- Pending reviews are read 20 pull requests per request instead of one at a time. A pull request GitHub cannot return no longer stops the ones after it from updating.
- All configured labels are found with one search, split only when GitHub's query length or result limits require it. Every result is still checked against the pull request's current labels. Those checks now cover 100 pull requests per request instead of 20.
- Assigned pull requests and labels refresh every minute instead of every 15 seconds, and the full sync runs every 15 minutes instead of every five. A failed full sync is retried after five minutes. The menu calls labels stale after three minutes and totals after 30.
- Automatic refreshes slow down once 2,500 points are used in the hour and pause at 4,000 until GitHub resets the count. GitHub can report more than one hourly count for the same user; the fullest one decides. The menu says so calmly, and **Refresh** still works.
- **Refresh** now updates label notifications as well as totals.
- The watch for a completed handoff lasts seven minutes instead of six, so the slower cadence does not miss events GitHub publishes late.
- Pull requests to this repository now run the unit tests and a universal release build on GitHub Actions.

## 0.5.1 — 2026-11-24

- Kept the GitHub sign-in across restarts. A single 401 from GitHub used to delete the saved token immediately, so the next login opened on the sign-in screen even when the same token had been accepted a second earlier. Codepulse now keeps syncing and asks you to sign in again only after GitHub has rejected the token at least three times over two minutes of awake time with no accepted request in between. The token is never deleted except by **Sign out**, and a new sign-in replaces it.
- Startup now waits for the network, the Keychain, GitHub outages, and rate limits instead of falling back to the sign-in screen when the login item launches before Wi-Fi reconnects. The menu shows **Connecting to GitHub…** and retries automatically. Failures that retrying cannot fix show the sign-in screen with the reason, without deleting the token or repeating a Keychain prompt.
- Initial sync retries every 15 seconds until the first snapshot exists, instead of waiting for the five-minute full-sync cycle.
- A network failure right after signing in no longer discards the new token.

## 0.5.0 — 2026-11-05

- Added a **Metric repositories** setting that leaves a repository's authored pull requests out of every metric, the activity chart, and the canonical export. `Keeper-Dating/review-ledgers` is excluded by default because review-loop rounds are recorded there as pull requests that merge within seconds, which had inflated merges and new work and pulled median merge time to zero.
- Excluded repositories are also skipped in authored-PR search and timeline fetches, so their volume no longer spends GitHub API quota or the search result ceiling.
- The live E2E harness and canonical metric capture honor `PR_THROUGHPUT_EXCLUDED_REPOSITORIES`.

## 0.4.1 — 2026-09-22

- Replaced the derived snapshot cache's SwiftData dependency with an atomic Foundation JSON store so startup and tests do not depend on the SwiftData macro plugin.
- Added a cross-instance file-backed persistence regression test and fixed the action-notification test helper for Swift 6 compilation.

## 0.4.0 — 2026-09-22

- Replaced the fixed action-label set with a live `Keeper-Dating` label catalog.
- Added per-label Loud, Persistent, and Quiet notification configuration with migration from existing fixed rules.
- Preserved GitHub label presence as the visibility authority, including unavailable configured labels and current repository colors.
- Added catalog pagination, deduplication, and settings search while retaining the existing sync cadence and notification state semantics.

## 0.3.4 — 2026-08-22

- Make the current GitHub label collection the sole authority for action-notification visibility.
- Fetch label-transition history separately and only when an application identity needs refreshing, avoiding inconsistent bulk timeline responses.
- Keep current labels visible and retry identity enrichment when GitHub serves delayed or malformed timeline data instead of failing the entire action sync.
- Remove stale rows immediately after their configured label disappears, without depending on label history.

## 0.3.3 — 2026-08-22

- Show action-label sync failures and stale data explicitly in the menu-bar status instead of reporting a verified snapshot as fully reconciled.
- Treat configured action-label data as stale when it has not completed a successful refresh within one minute.

## 0.3.2 — 2026-08-17

- Added a fourth configurable action-label rule for merge-ready pull requests.
- Kept label colors authoritative per pull request so repository-level GitHub color changes appear without redelivering seen notifications.
- Added larger explicit open buttons to action rows and an Open all action for launching every listed PR in the default browser.
- Migrated existing three-rule configurations without adding organization- or user-specific defaults to public builds.
- Fixed quoted-label search syntax so newly labeled PRs are discovered beyond the bounded fast-refresh fallback set.
- Retry startup after temporary locked/dark-wake Keychain failures instead of remaining disconnected until relaunch.

## 0.3.1 — 2026-08-13

- Clarified that the closing backlog is authored open work, distinct from the assigned-to-you menu-bar total.
- Added handoff cycles to the activity chart using the same selected-window and non-withdrawn definition as the Handoffs metric.

## 0.3.0 — 2026-08-12

- Replaced opening-cohort metrics with one exact rolling-window backlog ledger.
- Added open-at-start, new, re-entered, merged, closed, drafted, open-now, and net-change values.
- Made review acceptance use only approval and changes-requested events in the selected window, with its numerator and denominator visible.
- Added reopen events and complete paginated discovery of old authored PRs that remain open.
- Anchored every dashboard metric to one verified full-sync timestamp and advanced the canonical metric contract to v4.
- Invalidated pre-v0.3 timeline caches so the new ledger cannot be marked reconciled without authoritative reopen history.
- Preserved GitHub timeline order when lifecycle events share a timestamp, including fast suffix refreshes.
- Replaced provisional first-sync zeroes with an explicit verification state in both the popover and menu bar.
- Hardened canonical decoding against duplicate facts, unbalanced ledgers, and invalid median availability.

## 0.2.2 — 2026-08-11

- Prevented a slower general refresh from overwriting newer GitHub action-label state or seen state from the 15-second notification refresh lane.
- Added reconciliation gates immediately before every refreshed snapshot is saved and displayed.
- Made opening a macOS notification mark that PR's notification seen while keeping its label-authoritative feed row visible.
- Clarified VoiceOver guidance for action-label rows.

## 0.2.1 — 2026-08-11

- Kept Needs attention rows visible until their configured GitHub label is removed or the pull request closes.
- Changed row clicks and the bulk action to mark notifications seen without locally dismissing label-authoritative state.
- Restored rows dismissed by 0.2.0 as seen rows during the upgrade.

## 0.2.0 — 2026-08-11

- Replaced direct-mention inbox authority with configurable GitHub labels on open PRs in one organization.
- Added one-row-per-PR aggregation, per-label seen/dismissed state, source label colors, and priority-colored menu-bar dots.
- Added authoritative removal and remove/reapply detection using direct PR labels and GitHub labeled-event IDs.
- Reused the existing 15-second refresh lane; approved and merged five-second signals remain unchanged.
- Added action-label freshness diagnostics and fail-closed preservation of the last verified action state.
- Removed the GitHub `notifications` scope from new OAuth authorizations while retaining dormant mention/loud code for possible future use.
- Fresh public installs remain unconfigured and contain no personal organization or label defaults.

## 0.1.1 — 2026-08-10

- Fixed a configured release opening with GitHub sign-in disabled when an earlier build had saved a blank OAuth client-ID preference.
- Added regression coverage for bundled configuration, blank saved values, and explicit user overrides.
- Clarified in-app OAuth guidance when a release already includes a public client ID.

## 0.1.0 — 2026-08-10

Initial public release.

- Universal macOS menu-bar app for Apple silicon and Intel Macs.
- Rolling 48-hour, 7-day, and 30-day pull-request activity views.
- Merge completion, median open age, and review acceptance KPIs.
- Reconciled handoff and review-cycle metrics derived from GitHub timelines.
- Tag-only Needs attention inbox for verified direct mentions.
- Read-only GitHub Device Flow authentication with the token stored in Keychain.
- No bundled user data, metrics cache, preferences, notifications, or credentials.

This release is ad-hoc signed and not notarized. On first launch, macOS may require Control-clicking the app and choosing **Open**.
