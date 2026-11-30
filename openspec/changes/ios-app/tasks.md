# Tasks

Prerequisite: `cloudkit-sync` is complete through 4.4 (join, status binding, Production schema). Groups 2 and 3 follow group 1, which moves and splits files the sync work touched.

## 1. Package restructure for multi-platform (Mac behavior unchanged)

- [x] 1.1 Add `.iOS(.v26)` to `Package.swift` platforms and library products for `ArcCore` and `ArcMarkdown`. Guard `DistributedNotificationCenter` in `ChangeNotification.swift` with `#if os(macOS)` and add an in-process iOS path. Verify that `swift build`, `swift test`, and `xcodebuild -scheme ArcCore -destination 'generic/platform=iOS Simulator' build` succeed with warnings as errors.
- [x] 1.2 Port `ArcMarkdown` off AppKit with a `PlatformImage` alias and a pasteboard shim in `ImageLoader` and `MarkdownView`. Verify that `ArcMarkdownTests` pass on macOS and in the iOS simulator (`xcodebuild test`).
- [x] 1.3 Create the `ArcSync` target with `package` access. Move the CloudKit transport, zone bootstrap, `TrackerSyncSession`, `TrackerSyncDataSelection`, `TrackerSyncProductionSetup` and `TrackerSyncDevelopmentDatabase` into it, and add `TrackerSyncZones` for zone and environment naming. Keep the command-line harnesses and Mac signing checks in `ArcApp`. Move `CloudKitZoneBootstrapTests` and `CloudKitTrackerSyncSeedBatchTests` to `ArcSyncTests`. Add `ArcSync` and its tests to the `ArcPortable` scheme. Verify that `swift test` passes, that `ArcSync` builds for the iOS simulator, and that `ArcSyncTests` pass there.
- [x] 1.4 Create the `ArcUI` target with `package` access. Move `AppModel`, `ChangeFeed`, `Theme`, `Glyphs`, `TicketListModel`, `ViewSettings`, `TicketDraftStore`, the pasted-image types, the model display extensions, a `TextPasteboard` for copy actions, and the Markdown attachment resolver. Move the Mac keyboard and mouse shortcuts into `AppKeyboardMonitor` in `ArcApp`. Make `ChangeFeed` platform-conditional instead of a protocol. Move `AppModelTests`, `ChangeFeedTests`, `TicketListModelTests` and `TicketDraftStoreTests` to `ArcUITests`. Verify that `swift test` passes, the Mac `SnapshotTests` are unchanged, and the `ArcPortable` tests pass in the iOS simulator.
- [x] 1.5 Make `Theme` fonts semantic on iOS while keeping the current Mac values behind `#if os(macOS)`. Verify that the Mac snapshot tests are unchanged and that one color definition serves both platforms.

## 2. Shared sync session

- [ ] 2.1 Add a pending-change count and last successful sync time to `TrackerSyncSession`. Test them against the fake transport: offline with pending changes, after a successful pass, paused, and needs attention.
- [ ] 2.2 Replace the fixed poll with wake-up triggers: activation, connectivity (`NWPathMonitor`), CloudKit zone subscription pushes with registration that tolerates repeated calls, and debounced local writes. Keep passes serialized. Test that a reconnect or a simulated push starts exactly one pass, and that a missed push is covered by the next activation.
- [ ] 2.3 Show the pending count and last sync time in the Mac sync settings pane. Verify that the existing session and Production setup tests pass and that the Mac shows the new fields.

## 3. iOS app scaffolding and signing

- [x] 3.1 Add the `ArcMobile` package target (iOS screens, one public root scene) and `iOS/ArcMobile.xcodeproj` as a thin shell: the `@main` app (dark appearance enforced, accent tint), Info.plist, assets and a UI test target. Un-ignore `iOS/ArcMobile.xcodeproj` in `.gitignore`. Verify that `xcodebuild -project iOS/ArcMobile.xcodeproj -scheme ArcMobile -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build` succeeds with warnings as errors.
- [ ] 3.2 Add entitlements for the shared iCloud container, `aps-environment`, the remote-notification and background fetch modes, and the `BGTaskScheduler` identifier. Add iOS keys to `scripts/signing.env.example` and the `mise` tasks `ios-build` and `ios-device` (Development signing, Development CloudKit). Verify that the app installs on a personal device and that `CloudKitZoneBootstrap` reports ready.
- [ ] 3.3 Document the iOS build, device signing and container setup in the README. Verify that the documented commands run as written from a clean checkout.
- [x] 3.4 (Moved up from 8.3.) Add the `ios-testflight` mise task: fetch or create the App Store profile with `asc`, archive with manual signing (Production push and CloudKit), export, upload, and add the build to the internal TestFlight group. Verify that the build reaches TestFlight as VALID.

## 4. Joining and sync lifecycle on iOS

- [ ] 4.1 Build the first-launch flow: no iCloud account, no seeded tracker (Check Again), and ready to join (Join with progress). Join into an empty on-device database and open All Tasks when it finishes. Verify on a device against a Development tracker seeded from a disposable Mac database, and with a unit test for each state using the fake transport.
- [ ] 4.2 Make the join resumable across termination and reconnect. Test that killing the app mid-join and relaunching completes with the full tracker, and that no records are duplicated.
- [ ] 4.3 Wire the triggers: activation, reconnect, silent push, pull to refresh, local writes, and `BGAppRefreshTask`. Verify on a device that a Mac CLI edit appears on the open phone without navigation, and that an airplane-mode edit is delivered after reconnect.
- [ ] 4.4 Add the sync status UI: a status indicator in the root toolbar, and a Settings › Sync screen with state, pending count, last sync and errors. Add account-change handling: pause on mismatch, resume on the same account, and Erase and Rejoin with a warning that names the pending count. Test each account transition against the fake transport, and check the status UI with snapshot tests.
- [ ] 4.5 Add the read-only Conflicts list and detail with copy actions, backed by the existing conflict store. Test with seeded conflict rows that viewing makes no mutation and that copy yields the displaced value.

## 5. iOS navigation, lists and board

- [ ] 5.1 Build the root navigation with `NavigationSplitView`: All Tasks, Parents, active projects, and a collapsed Archived section. Verify that iPhone pushes a screen and that iPad landscape shows a sidebar, with UI tests on both simulators.
- [ ] 5.2 Build the status-grouped list with shared glyphs, project labels in All Tasks, the waiting-on badge, and empty states. Verify with snapshot tests for each scope, and a test that empty groups are hidden.
- [ ] 5.3 Build the board with horizontally paged status columns and drag between columns to change status. Verify with a UI test that dragging ARC-5 to In Review updates its status.
- [ ] 5.4 Add the per-scope layout and filters (parent, priority, project in All Tasks, Show subtasks), persisted on the device and not synced. Test that settings persist across relaunch and do not appear in the sync outbox.
- [ ] 5.5 Add context menus and swipe actions: status, priority, parent, move project, copy ID, copy title, share, and delete with a confirmation that names the count. Verify each action with `TrackerModel` tests and a UI test for copy ID and cancel delete.
- [ ] 5.6 Add `.searchable` search across identifiers, titles and descriptions, with exact identifier matches (including TEMP references) ranked first. Test the ranking with `TicketQuery`-backed unit tests.

## 6. Ticket detail and editing

- [ ] 6.1 Build the detail screen: header, rendered description, property rows (status, priority, project, parent, labels, milestone, waiting_on) with glyph menus and pickers, children with progress, relations and links. Verify with snapshot tests of a fully populated ticket and a UI test that changing the priority persists.
- [ ] 6.2 Add Markdown interactions on iOS: toggle task-list items in the source, open ticket identifier links, and copy code. Test that a task-list toggle rewrites the source, and add a UI test that tapping ARC-7 pushes its detail.
- [ ] 6.3 Build a `UITextView`-backed multiline editor for the title, description, comments and replies, with drafts persisted through `TicketDraftStore`. Test that a draft survives relaunch and is absent from the outbox.
- [ ] 6.4 Add the comment thread with replies, an agent identity label, and edit and delete for the user's own comments. Verify with snapshot tests and a model test that replies stay nested after sync.
- [ ] 6.5 Add pickers for parent, relations and labels with ticket search and create-on-first-use labels. Test that adding "blocks ARC-9" shows the inverse relation on ARC-9.

## 7. Creation, projects and attachments

- [ ] 7.1 Add the Create Ticket sheet from any scope, with defaults from the current project or parent and all fields. It works offline with a TEMP reference. Test offline creation and promotion to ARC-n after a sync with the fake transport, and that a TEMP link still opens the ticket afterward.
- [ ] 7.2 Add project management: create, rename, archive and unarchive, and delete with a confirmation that names the ticket count. Verify with `TrackerModel` tests and a UI test for delete confirmation.
- [ ] 7.3 Add attachments from Files, Photos and the camera, link attachments, and embedded image insertion into Markdown. Offline additions stay staged and show a pending mark. Verify on a device that an offline photo shows pending and then clears after reconnect, and that the image opens on a Mac.
- [ ] 7.4 Add on-demand attachment and embedded-image download into a purgeable cache, with an unavailable-offline state. Test cache hits and misses and the offline placeholder, and verify on a device that a Mac-uploaded PDF opens on the phone.

## 8. Integration and release

- [ ] 8.1 Run the iPhone and Mac matrix on a disposable Development tracker. Covers: join, offline create and edit on both devices, conflicting description edits (recover on the phone), delete versus offline edit, attachments both ways, and an account switch with pending changes. Record pass/fail evidence in `openspec/changes/ios-app/device-verification.md`.
- [ ] 8.2 Do an accessibility and iPad pass: Dynamic Type at accessibility sizes, 44 pt targets, VoiceOver labels for glyphs, and iPad split view in both orientations. Verify with UI tests and record any issues as Arc tickets.
- [ ] 8.3 Using `ios-testflight` (task 3.4), upload a build, join with disposable Production data, and then join the real tracker. Record the result in `device-verification.md`.

## Workflow follow-up

- Archive the change once 8.3 passes, after `cloudkit-sync` is archived (its `tracker-sync` spec should exist in the main tree first).
- Consider follow-up changes: `waiting_on` push notifications, a share extension for quick capture, and widgets.
