# Spec Delta

## Purpose

Defines how the user browses, creates and edits Arc tickets on iPhone (and on iPad through the same adaptive layout), with the tracker features of the Mac app adapted to touch.

## ADDED Requirements

### Requirement: Root navigation
The app SHALL list All Tasks, Parents and the active projects alphabetically, with archived projects in a collapsed Archived section. Choosing an entry SHALL push its tickets. On a regular-width iPad the same entries SHALL appear in a persistent sidebar beside the content.

#### Scenario: Open a project on iPhone
- **WHEN** the user taps the project "Website" on the root screen
- **THEN** a screen titled "Website" shows only that project's tickets, and Back returns to the root

#### Scenario: Adaptive iPad layout
- **WHEN** the app runs full screen on an iPad in landscape
- **THEN** the root entries appear in a sidebar and the selected entry's tickets appear beside it

### Requirement: Status-grouped list
The list layout SHALL group tickets by status in workflow order. Each row SHALL show the status glyph, priority glyph, identifier, title, and a person badge when the ticket is waiting on the user. In All Tasks, each row also shows its project. Empty groups are hidden.

#### Scenario: Waiting-on badge
- **WHEN** an agent sets ARC-12 to waiting on the user
- **THEN** ARC-12's row shows the person badge after the change reaches the device

### Requirement: Board layout
The board layout SHALL show one column per status. The user SHALL be able to page or scroll horizontally between columns on iPhone. Dragging a card to another column SHALL change the ticket's status.

#### Scenario: Drag card to In Review
- **WHEN** the user long-presses ARC-5 in In Progress and drops it in the In Review column
- **THEN** ARC-5's status becomes In Review and the change is saved locally at once

### Requirement: Layout and filters per scope
Each scope (All Tasks, each project, each parent's children) SHALL offer the list or board layout, filters for parent and priority, a project filter in All Tasks, and a "Show subtasks" toggle. The device SHALL remember the layout and filters for each scope across launches. Layout state SHALL NOT sync to other devices.

#### Scenario: Remembered layout
- **WHEN** the user picks the board for "Website", quits, and relaunches
- **THEN** "Website" opens as a board, and the Mac's layout for "Website" is unchanged

### Requirement: Row quick actions
Ticket rows and cards SHALL offer, from a long-press menu, the actions to change status, priority or parent, move to another project, copy the identifier, copy the title with the identifier, share the ticket, and delete. Swipe actions SHALL offer at least changing the status and deleting.

#### Scenario: Copy identifier
- **WHEN** the user long-presses ARC-5 and chooses "Copy ID"
- **THEN** the pasteboard contains "ARC-5"

### Requirement: Ticket detail
The ticket detail screen SHALL show the identifier, title, rendered Markdown description, status, priority, project, parent, children with progress, labels, milestone, `waiting_on`, relations, links, attachments, and the comment thread with replies. Each property SHALL be editable in place through native menus or pickers.

#### Scenario: Change priority on detail
- **WHEN** the user opens ARC-5, taps its priority, and chooses Urgent
- **THEN** ARC-5 shows the Urgent glyph and the change is saved locally at once

### Requirement: Markdown rendering parity
Descriptions and comments SHALL render the same GitHub Flavored Markdown as the Mac app: headings, emphasis, lists, tables, block quotes, highlighted fenced code, images, task lists, and ticket identifier links. Tapping a task-list checkbox SHALL toggle it in the source. Tapping a ticket identifier SHALL open that ticket.

#### Scenario: Toggle a task-list item
- **WHEN** the user taps an unchecked task-list item in a description
- **THEN** the description's Markdown source changes that item to checked and the rendered checkbox becomes checked

#### Scenario: Follow a ticket link
- **WHEN** the user taps "ARC-7" in a comment
- **THEN** the detail screen for ARC-7 is pushed

### Requirement: Editing Markdown text
The user SHALL be able to edit a ticket's title and description, and write or edit comments and replies, in multiline editors. An unsent draft SHALL survive leaving the screen and relaunching the app.

#### Scenario: Draft survives relaunch
- **WHEN** the user types a comment on ARC-5, closes the app without sending, and reopens ARC-5
- **THEN** the comment editor contains the unsent text

### Requirement: Create tickets
The user SHALL be able to create a ticket from any scope. The new ticket SHALL default to the current project or parent and accept the title, description, status, priority, parent, labels and milestone. Creation SHALL work offline.

#### Scenario: Create offline
- **WHEN** the device is offline and the user creates "Fix login" in "Website"
- **THEN** the ticket appears at once with a temporary reference such as TEMP-3 and is listed under "Website"

### Requirement: Relations, parents and labels
The user SHALL be able to search for and choose a parent ticket. The user SHALL be able to add and remove blocks, blocked-by, related and duplicate relations, and to add or remove labels, creating a label on first use.

#### Scenario: Add a blocking relation
- **WHEN** the user adds "blocks ARC-9" to ARC-5
- **THEN** ARC-5 lists ARC-9 under Blocks and ARC-9 lists ARC-5 under Blocked by

### Requirement: Attachments from the device
The user SHALL be able to attach files from the Files picker, images from the photo library, and photos from the camera, and to add web links. Images can also be inserted into a description or comment as embedded Markdown images. Attachments added offline SHALL appear at once and be marked pending until uploaded.

#### Scenario: Attach a photo offline
- **WHEN** the device is offline and the user attaches a photo from the library to ARC-5
- **THEN** ARC-5 shows the photo marked pending, and the mark clears after the upload is confirmed online

### Requirement: Search
The app SHALL provide search across ticket identifiers, titles and descriptions. A result SHALL open the ticket. An exact identifier, including a temporary reference, SHALL be the first result.

#### Scenario: Search by identifier
- **WHEN** the user searches "arc-12"
- **THEN** ARC-12 is the first result

### Requirement: Projects management
The user SHALL be able to create, rename, archive and unarchive projects, and to delete one after a confirmation that names how many tickets it deletes.

#### Scenario: Delete a project
- **WHEN** the user deletes "Scratch" with 4 tickets and confirms
- **THEN** "Scratch" and its 4 tickets are removed

### Requirement: Delete with confirmation
Deleting tickets from a row, a swipe or the detail screen SHALL ask for confirmation, naming the count when several tickets are affected.

#### Scenario: Cancel delete
- **WHEN** the user swipes to delete ARC-5 and taps Cancel in the confirmation
- **THEN** ARC-5 remains

### Requirement: Empty states
Empty scopes, empty search results and a tracker that has not joined SHALL show an explanatory empty state, with the relevant action where one exists.

#### Scenario: Empty project
- **WHEN** the user opens a project with no tickets
- **THEN** the screen explains that there are no tickets and offers New Ticket
