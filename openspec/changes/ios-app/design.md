# Design

## Context

Arc is a single SwiftPM package with `platforms: [.macOS(.v26)]` and two executables. Domain logic, GRDB storage, reference allocation and the whole sync engine (`TrackerSyncWorker`, capture, merge, enrollment storage) live in `ArcCore`, which has no AppKit imports. The only macOS-only API there is `DistributedNotificationCenter` in `ChangeNotification.swift`. The CloudKit side is in the `ArcApp` executable: `CloudKitTrackerSyncTransport`, `CloudKitZoneBootstrap`, and the development-only `TrackerSyncDevelopment`. `ArcMarkdown` uses AppKit only for `NSImage` (image loading and display) and `NSPasteboard` (copy code).

Several `ArcApp` files are already free of AppKit and reusable: `Theme`, `Glyphs`, `Components`, `TicketListModel`, `ViewSettings`, `TicketDraftStore`, `ParentsView`, `TicketPicker`, `TicketsView` and `CreateTicketSheet`. `AppModel` mixes portable state (selection, routes, reload, mutations) with `NSEvent` keyboard handling and pasteboard access. The Mac views are tuned for a dense, keyboard-driven window: hover, `onKeyPress`, `NSTextView`-backed editors.

`cloudkit-sync` is complete through task 4.4: resumable seed and join, opt-in and status binding, and a deployed and smoke-tested Production schema. The Mac app drives it through `TrackerSyncSession`. See the proposal for motivation.

## Goals / Non-Goals

**Goals:**
- One sync engine and one domain layer for both platforms. iOS adds no second persistence or merge path.
- Share view state, design tokens and glyphs across platforms, and write views that are natively iOS where interaction differs.
- Keep `swift build` and `swift test` on macOS working unchanged. Mac CI and scripts are unaffected.

**Non-Goals:**
- Rewriting the Mac UI onto shared views. The Mac keeps its own views. Shared code is the model layer and small leaf components.
- Running the CLI or MCP server on iOS, or multi-process database access on iOS.
- Guaranteed background delivery latency. iOS decides when background work runs.
- Push notifications for `waiting_on` (a candidate follow-up that would reuse the CloudKit subscription added here).

## Decisions

1. **Package restructure: libraries, an iOS UI target, and a thin Xcode app shell.** Add `.iOS(.v26)` to `platforms` and expose `ArcCore`, `ArcMarkdown`, `ArcSync` and `ArcUI` as library products. The sync API in `ArcCore` and `ArcSync` uses `package` access, so the sync engine stays off the public surface the CLI and MCP libraries expose. Code outside this package cannot see `package` symbols, so the iOS screens live in a package target (`ArcMobile`) that exposes one public root scene. `iOS/ArcMobile.xcodeproj` is only a shell: the `@main` entry point, Info.plist, entitlements, assets, and a UI test target. SwiftPM cannot produce a signed iOS `.app`, and the Mac's `scripts/bundle.sh` approach does not translate to device provisioning. *Alternatives:* making the sync API `public` would widen every library's surface. XcodeGen or Tuist add a toolchain dependency for one small target. Converting the whole repo to an Xcode project would break the `swift build`/`swift test` workflow and `scripts/dev.sh`.

2. **New `ArcSync` target for CloudKit.** Move the CloudKit transport, the zone bootstrap, `TrackerSyncSession` and its portable collaborators (`TrackerSyncDataSelection`, `TrackerSyncProductionSetup`, `TrackerSyncDevelopmentDatabase`) from `ArcApp` into `ArcSync`, which depends on `ArcCore` and CloudKit. Zone and environment naming moves into `TrackerSyncZones`, so the transport no longer reaches into the Mac's launcher code. The command-line harnesses (`TrackerSyncDevelopment`, `TrackerSyncDevelopmentUI`, `TrackerSyncFullDevelopment`, `TrackerSyncProductionSmoke`, `TrackerSyncProductionUI`), the Mac code-signing checks (`TrackerSyncProductionSigning`, which uses macOS-only `SecCode`/`SecTask`) and the settings pane stay in `ArcApp`. On iOS the zone bootstrap trusts the configured container key, because iOS cannot read its own entitlements and an installed app always runs with the provisioned ones. This keeps CloudKit out of `ArcCore`, which the CLI links. The CLI must not need CloudKit entitlements.

3. **New `ArcUI` target for shared presentation logic.** Move the portable files (`AppModel`, `ChangeFeed`, `Theme`, `Glyphs`, `TicketListModel`, `ViewSettings`, `TicketDraftStore`, the pasted-image types and the model display extensions) into `ArcUI`, along with the Markdown attachment resolver. `AppModel` keeps its name, so the Mac views did not change. Its AppKit parts went to `ArcApp`: window shortcuts and mouse buttons in `AppKeyboardMonitor`, and opening files with `NSWorkspace`. Copy actions take a `TextPasteboard`, so tests record copied text instead of using a real pasteboard. `Theme` keeps one color definition. Fonts are the dense Mac sizes on macOS and Dynamic Type styles on iOS, where Markdown sizes scale with `UIFontMetrics` and rows are at least 44 pt. *Alternative:* copying `Theme` and `Glyphs` into the iOS target would violate the shared-token requirement and drift.

4. **`TrackerSyncSession` owns sync on both platforms.** `cloudkit-sync` shipped `TrackerSyncSession`: one `@Observable` object per database that owns the worker. It exposes status (off, active, paused, needs attention), progress, enrollment and guided setup, and it fences work on account changes. iOS reuses it instead of adding a second controller. The iOS work adds what a phone needs to it: a pending-change count and last-sync time for the status UI, and wake-up triggers to replace the 10-second poll while backgrounded. The triggers are app activation, an `NWPathMonitor` transition to satisfied, a CloudKit zone subscription notification, pull to refresh, a debounced local write, and `BGAppRefreshTask`. Passes stay serialized, because the engine assumes one worker per database. The Mac gets the same triggers, so the logic is tested once.

5. **CloudKit change notifications.** Register a `CKRecordZoneSubscription` on the tracker zone with silent pushes (`shouldSendContentAvailable`). iOS needs the `aps-environment` and `remote-notification` background mode entitlements. A silent push only wakes `TrackerSyncSession`; the engine still fetches with its stored change token, so a missed push only delays sync. `BGAppRefreshTask` is a best-effort backstop. *Alternative:* a polling timer while foregrounded (what the Mac preview does) uses battery and gives nothing while backgrounded.

6. **On-device storage.** Use the Application Support directory in the app sandbox, as `Database.defaultPath` already does through `FileManager`. Keep it in the device backup (do not exclude it) so a restore keeps unsent changes. The engine's account binding then pauses safely if the restored device uses a different account. Put attachment byte caches in `Caches/`, so the system can purge them (spec: purgeable cache). Put staged uploads in Application Support until confirmed. App groups are not needed until a widget or share extension exists.

7. **Live refresh without distributed notifications.** On iOS the app is the only writer process, so `ArcChange.post()` uses `NotificationCenter.default`. `ChangeFeed` stays one type with platform branches. On iOS it listens for that in-process notification (which catches writes through a second store, such as the sync worker's) and for `UIApplication.didBecomeActiveNotification`, alongside GRDB region observation and the `PRAGMA data_version` poll it already uses. *Alternative:* a protocol with two implementations would duplicate the debounce and poll logic for a few lines of difference.

8. **iOS views are new, reuse is at leaf level.** The iOS target uses `NavigationSplitView` with a sidebar, content and detail. That collapses to a stack on iPhone and gives a sidebar on iPad for free (spec: Root navigation). List rows reuse the shared glyphs and row content. Board columns use a horizontal paging `ScrollView` with `.draggable`/`.dropDestination`. Detail fields use `Menu` and `Picker` with glyph labels. Editors use a `UITextView`-backed multiline editor with Markdown image insertion, which mirrors `MarkdownTextEditor`'s behavior. Attachments use `PhotosPicker`, the camera, and `fileImporter`. Quick actions use `.contextMenu` and `.swipeActions`. Search uses `.searchable` on the root and scopes, backed by the existing `TicketQuery`.

9. **ArcMarkdown portability.** Introduce a `PlatformImage` typealias (`NSImage`/`UIImage`) in `ImageLoader` and `MarkdownView`, and a small pasteboard shim for "copy code". The parser, linker and highlighter are already portable. Extend `MarkdownLinkerTests` and the renderer tests to run in the iOS simulator test plan.

10. **Conflict recovery UI reads the existing conflict store.** The conflict store used by `arc sync conflicts` is the data source for a read-only Settings › Sync › Conflicts list and detail screen with copy actions. No new storage. If the CLI's formatting lives in `ArcAgentKit`, move only the DTO it needs into `ArcCore`, so iOS does not link the MCP SDK.

11. **Join flow and states.** iOS reuses the guided setup in `TrackerSyncProductionSetup`. Its `discover` returns `.download` when exactly one completed tracker exists in the account, and it refuses a new upload unless the local database is a source. The iOS database is never a source, so an empty tracker reports "can receive data from iCloud but can't start a new upload", which the iOS UI shows as "Set up iCloud Sync on a Mac first" with Check Again. The first-launch screens map the routes: no account, no tracker yet or an unfinished upload (Check Again), several trackers (blocked), ready to join (Join, then download progress). "Use a different account" offers Erase and Rejoin, which deletes the local database and caches after a warning that names the pending count (spec: Account boundaries on iOS).

12. **Signing and distribution.** iOS bundle ID: `<mac bundle id>.ios` or a sibling. The entitlement uses the same iCloud container as the Mac app. Add `mise` tasks `ios-build` (simulator), `ios-device` (Development signing, Development CloudKit), and `ios-testflight` (archive, export, and upload with `asc`). Read IDs from the same `.local/signing.env`, with iOS-specific keys added to `scripts/signing.env.example`. TestFlight builds always use the **Production** CloudKit environment.

## Risks / Trade-offs

- **TestFlight always uses Production CloudKit** → The Production schema is deployed (`cloudkit-sync` 4.4), so this no longer blocks. Still use Development-signed device builds and disposable trackers for the build-out, and join the real tracker only after the device matrix passes.
- **Package restructure churns many Mac files** → Do it as pure moves in separate commits. Verify with `swift build`, `swift test`, the Mac snapshot tests and `scripts/bundle.sh` before any iOS UI work.
- **Background sync is unreliable on iOS** → Treat it as best-effort. Foreground activation and reconnect triggers guarantee correctness. The status UI shows pending changes so the user knows whether an edit has left the device.
- **Large trackers make the first join slow on cellular** → Attachment bytes are on demand, so the join is text and metadata only. Show progress, keep the join resumable, and keep the screen awake during the join while it is visible.
- **Two UIs to keep at parity** → Shared `TrackerModel` mutations and tests keep behavior aligned. Each new Mac feature ticket gets an "iOS follow-up?" check.
- **A device restore onto a different account** → The account binding in `cloudkit-sync` pauses sync. Erase and Rejoin is the explicit escape hatch.

## Migration Plan

1. Restructure the package (Decisions 1–3, 7, 9). Ship it as a Mac-only refactor with no behavior change, and verify existing tests and the Mac bundle.
2. Build the iOS app against Development CloudKit on a personal device with a disposable tracker.
3. Run the first TestFlight build against Production with disposable data, then join the real tracker.

Rollback: the iOS app is additive. Deleting it from the device leaves the tracker intact in CloudKit and on the Macs. Its unsent changes are lost only if the app is deleted while offline, and the sync status warns about pending changes.

## Open Questions

- The exact bundle ID and display name for the iOS app ("Arc" may collide on the home screen with other apps). This can be chosen during scaffolding.
- Whether the iOS root should be a plain list or a tab bar (Tasks, Search, Settings). It is a UI detail inside the iOS views group that does not change the specs. Start with the list root and `.searchable`.
