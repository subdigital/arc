# Proposal

## Why

Arc is only usable at a Mac. The user needs to triage tickets, answer agents that are waiting on them, and capture work on the go. CloudKit tracker sync (`cloudkit-sync`) now replicates the whole tracker offline-first. That makes a native iPhone client practical without a server.

## What Changes

- Add a native iOS 26 app (iPhone-first) that joins an existing synced tracker. It keeps a full local copy of the tracker on the device, works fully offline, and syncs when a connection returns.
- Reach parity with the Mac app's tracker features:
  - Projects (including archived ones), All Tasks, and the Parents overview.
  - Status-grouped list and board layouts, with per-scope filters.
  - Ticket detail: rendered Markdown, interactive task lists, and ticket links.
  - Creating and editing tickets: status, priority, parent, project, labels, milestone, and `waiting_on`.
  - Comments and replies, relations, links, and file and image attachments.
  - Search, and deleting tickets with confirmation.
- Show the same Linear-style dark design as the Mac app: the same tokens, status and priority glyphs, and Markdown styling. Use native iOS 26 navigation, sheets, menus and Liquid Glass bars, and touch idioms such as swipe actions, long-press menus, pull to refresh, and the photo picker and camera for attachments.
- On iOS, show sync state, enrollment (join only), account changes, and read-only conflict recovery in the app, because iOS has no CLI.
- Restructure the Swift package so `ArcCore`, sync, Markdown rendering and the shared view logic build for iOS as well as macOS. Move the CloudKit transport and the sync session out of `ArcApp` into a shared module. Make the macOS-only change notifications conditional.
- Add an iOS app project with a TestFlight and personal-device signing path that uses the same iCloud container as the Mac app.
- iPad runs the same app. It gets a sidebar, list and detail split view where `NavigationSplitView` provides one for free. There is no iPad-specific design work.

Out of scope: the CLI, the MCP server, skill and CLI installation, Linear import and reset, seeding a tracker from iOS, App Store submission, widgets, share extensions, push notifications for `waiting_on`, and iPad keyboard shortcut parity.

## Capabilities

### New Capabilities

- `ios-tracker-views`: Navigation, the list and board layouts, ticket detail, and the create, edit, comment, relation and attachment flows on iPhone, with an adaptive split view on iPad.
- `ios-sync`: Joining a synced tracker from iOS, offline-first operation, sync in the foreground and background, visible sync and account state, and on-device conflict recovery.
- `ios-appearance`: How Arc's Linear-style tokens, glyphs and Markdown styling apply to a touch-sized, native-chrome iOS interface.

### Modified Capabilities

None in the main spec tree. The specs for the unarchived `bootstrap-arc-tracker` (`app-appearance`, `issue-views`) and `cloudkit-sync` (`tracker-sync`) changes describe macOS behavior. The new capabilities extend them to iOS without changing Mac requirements. `tracker-sync` names "Macs" and CLI-only conflict recovery; `ios-sync` adds the iOS device and an in-app recovery path.

## Impact

- **Package:** Add an iOS platform and library products. Extract the shared UI model target and a CloudKit sync target from `ArcApp`. Port `ArcMarkdown` off AppKit (`ImageLoader`, `MarkdownView`). Make `ChangeNotification` conditional for macOS.
- **New code:** An iOS app target, its Xcode project, entitlements (the same CloudKit container, push for CloudKit subscriptions, background refresh), and signing scripts and mise tasks for the iOS build.
- **Dependencies:** GRDB, swift-markdown and HighlightSwift already support iOS. No new third-party dependencies.
- **CloudKit:** No schema change. TestFlight builds use the Production CloudKit environment, whose schema `cloudkit-sync` task 4.4 already deployed. Development builds on a device use the Development environment.
- **Tests:** Existing `swift test` suites stay on macOS. New iOS-simulator test runs cover the shared UI models and the iOS app.
