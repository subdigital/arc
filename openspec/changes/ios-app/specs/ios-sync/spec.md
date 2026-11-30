# Spec Delta

## Purpose

Defines how the iOS app joins and stays in sync with a CloudKit-synced Arc tracker while keeping every read and edit available offline on the device.

## ADDED Requirements

### Requirement: Join only
The iOS app SHALL join an existing seeded tracker in the user's iCloud account into an empty on-device database. It SHALL NOT seed a tracker. If no seeded tracker exists, it SHALL explain how to seed from a Mac and offer to check again.

#### Scenario: No tracker yet
- **WHEN** the app first launches signed into an iCloud account with no seeded tracker
- **THEN** it explains that a Mac must seed the tracker first and shows a Check Again action

#### Scenario: Join a seeded tracker
- **WHEN** the app first launches and a seeded tracker exists in the account
- **THEN** after the user confirms joining, the app downloads the tracker, shows progress, and opens All Tasks when the join completes

### Requirement: Resumable join
An interrupted join SHALL resume from where it stopped after relaunch or reconnect, without discarding records it already received or requiring the user to start over.

#### Scenario: App killed during join
- **WHEN** the app is terminated halfway through joining and relaunched online
- **THEN** the join continues and finishes with the complete tracker

### Requirement: Offline-first local database
After joining, all browsing and edits SHALL read and write the on-device database without waiting for the network. Text and metadata of every synced record SHALL be available offline.

#### Scenario: Edit in airplane mode
- **WHEN** the device is in airplane mode and the user changes ARC-5 to Done and adds a comment
- **THEN** both changes appear at once and persist across relaunch while still offline

### Requirement: Deliver changes on reconnect
Local changes SHALL be sent when connectivity returns, without user action, and without loss or duplication across app restarts. New tickets SHALL receive their permanent identifier after their first successful sync, and links to their temporary reference SHALL keep working.

#### Scenario: Offline ticket promoted
- **WHEN** the user creates TEMP-3 offline and the device later reconnects
- **THEN** the ticket receives the next permanent identifier such as ARC-140, and opening a link to TEMP-3 on this device still opens it

### Requirement: Foreground and background refresh
The app SHALL sync when it becomes active, when connectivity returns, and when CloudKit reports changes to the tracker. It SHALL also sync opportunistically in the background when iOS allows it. Changes received while visible SHALL appear without a manual refresh. Pull to refresh SHALL start a sync.

#### Scenario: Mac edit appears on phone
- **WHEN** the app is open on the phone and an agent on the Mac changes ARC-5's status
- **THEN** the phone shows the new status without the user navigating away and back

### Requirement: Visible sync state
The app SHALL show whether sync is up to date, syncing, offline with pending changes (with a count), paused, or needs attention. A sync status screen SHALL show the last successful sync time and any error that needs action.

#### Scenario: Pending changes offline
- **WHEN** the device is offline with 3 unsent changes
- **THEN** the app shows that it is offline with 3 pending changes

### Requirement: Account boundaries on iOS
If the iCloud account signs out or changes, sync SHALL pause, and the local tracker SHALL stay readable and editable. Pending changes SHALL NOT be sent to a different account. Returning to the original account SHALL resume sync. Using a different account SHALL require the user to explicitly erase the local tracker and join again, with a warning that names any unsent changes.

#### Scenario: Different account signed in
- **WHEN** the device's iCloud account changes while 2 changes are pending
- **THEN** sync pauses, the app explains the account mismatch, and the 2 changes are not uploaded to the new account

### Requirement: In-app conflict recovery
When a local edit is displaced by a conflicting cloud value or a deletion, the app SHALL keep the displaced value. It SHALL show it in a read-only list of recent conflicts, with the ticket, the field, both values and the reason. The user SHALL be able to copy a displaced value. Viewing a conflict SHALL NOT change the tracker.

#### Scenario: Description conflict on phone
- **WHEN** the phone and a Mac edit ARC-5's description differently and the Mac's value wins
- **THEN** the phone shows the Mac's description and lists a conflict for ARC-5 from which its own text can be copied

### Requirement: On-demand attachment bytes on iOS
The app SHALL download attachment and embedded-image bytes when they are opened or displayed, and cache them locally. Offline, an attachment without local bytes SHALL show its name and that it is unavailable. The cache SHALL be purgeable by the system without losing synced data.

#### Scenario: Open attachment offline
- **WHEN** the user opens a PDF attachment that was never downloaded while offline
- **THEN** the app shows the file name and that it is unavailable offline

### Requirement: Device-local state stays local
Layout, filters, navigation state and drafts SHALL remain on the device and SHALL NOT sync.

#### Scenario: Draft not synced
- **WHEN** the user has an unsent comment draft on the phone
- **THEN** the draft does not appear on any Mac
