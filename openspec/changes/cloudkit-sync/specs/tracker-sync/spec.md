# Tracker sync

## Purpose

Keep the full Arc tracker consistent across Macs signed into the same iCloud account without blocking local work.

## ADDED Requirements

### Requirement: Explicit seeding and joining
Sync SHALL be off by default. One designated database SHALL seed a new tracker. Joining that tracker SHALL require an empty database or a database already bound to that tracker; Arc SHALL NOT merge or replace independently populated databases.

#### Scenario: Joining with existing data
- **WHEN** a user attempts to join from a nonempty unrelated database
- **THEN** Arc refuses without overwriting or uploading its data and explains how to back it up and join from an empty database

### Requirement: Guided iCloud Sync setup
Supported signed builds SHALL offer iCloud Sync setup in normal Settings without a command-line flag or a tracker UUID. Before the first upload, Arc SHALL verify a local database and attachment backup and request confirmation. Arc SHALL find existing Arc data in the same iCloud account and download it into a separate database without replacing the Mac’s existing data.

#### Scenario: First and second Mac setup
- **WHEN** a user sets up sync on the first Mac and later chooses to get their Arc data on another Mac
- **THEN** Arc backs up the source before asking to upload and offers the completed iCloud data to the second Mac without requiring a shared identifier or overwriting local data

### Requirement: Account boundaries
Sync SHALL pause on sign-out or account mismatch without disabling local work. Returning to the same account SHALL resume pending changes; a different account SHALL require a separate database.

#### Scenario: Switch accounts with edits pending
- **WHEN** the enrolled account is replaced by another iCloud account
- **THEN** the existing database stays usable locally and its pending changes are not uploaded into the other account

### Requirement: Durable offline changes
Arc SHALL make app, CLI, and MCP mutations available locally without requiring a network connection and SHALL resume sending and receiving them across restarts without skipping or duplicating changes.

#### Scenario: CLI mutation while app is closed
- **WHEN** the CLI edits a ticket offline while the app is closed and both Macs later relaunch online
- **THEN** the remote Mac receives the edit and retrying delivery does not duplicate it

### Requirement: Conflict recovery
Arc SHALL merge independent field changes. If both devices change the same field differently, the accepted cloud value SHALL remain and the displaced local value SHALL be available through read-only CLI recovery.

#### Scenario: Same field versus different fields
- **WHEN** both Macs edit the description to different values and only one changes the priority
- **THEN** both Macs converge on the cloud-accepted description and the new priority, and the losing Mac can inspect its alternate description through the CLI

### Requirement: Delete wins
A synced deletion SHALL prevent a stale edit from resurrecting the record. Arc SHALL preserve unsynced user edits displaced by deletion for CLI recovery without recreating the deleted record.

#### Scenario: Delete versus offline edit
- **WHEN** one Mac deletes a ticket and the other reconnects with an offline edit to it
- **THEN** the ticket remains deleted and the unaccepted edit is recoverable through the CLI

### Requirement: Import Linear before enrollment
Linear import and reset SHALL be available only before a database is sync-enrolled. Seeding SHALL preserve imported ticket identities, relationships, and attachments. Ordinary edits and deletes of imported data SHALL sync with the same rules as for native data.

#### Scenario: Seed a completed import
- **WHEN** the primary Mac seeds a database after a local Linear import and a fresh Mac joins
- **THEN** the joining Mac receives the imported data without running a Linear command
- **AND** subsequent edits and deletes sync normally

#### Scenario: Attempt import or reset after enrollment
- **WHEN** a user runs Linear import or reset on an enrolled database, including while sync is paused
- **THEN** Arc explains the pre-enrollment requirement and makes no changes

### Requirement: Complete tracker sync
Production sync SHALL include projects, tickets and their hierarchy, comments and replies, labels and assignments, milestones, relations, links, and uploaded attachments including embedded Markdown assets. Window state and layout SHALL remain per machine.

#### Scenario: Joining reconstructs the tracker
- **WHEN** a fresh Mac joins a fully seeded tracker
- **THEN** it can navigate the same tracker records and relationships and open synced files online without inheriting the source Mac's layout

### Requirement: On-demand attachment bytes
Arc SHALL sync attachment metadata independently of downloading attachment bytes. A downloaded copy SHALL NOT be required for offline browsing of ticket text and metadata. Files added offline SHALL remain staged until their upload is confirmed.

#### Scenario: Opening an attachment before or after reconnect
- **WHEN** the user opens a synced attachment whose bytes are not local
- **THEN** Arc fetches it on demand when online, or shows its name and that it is unavailable when offline

### Requirement: Visible sync state
Arc SHALL expose whether sync is off, active, paused, or needs attention and SHALL keep unsent local work when temporarily unavailable. During active operations, Arc SHALL show a meaningful status label and a progress bar when a reliable total is available, or an indeterminate progress indicator otherwise.

#### Scenario: Recover from loss of connectivity
- **WHEN** the network drops while uploads are pending and later returns
- **THEN** Arc indicates that work is pending or paused and resumes delivery without making the user re-enter the changes
