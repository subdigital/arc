# Spec Delta

## Purpose

Defines how Arc's Linear-style visual language carries over to iOS: the same dark palette, glyphs and Markdown styling, at touch-appropriate sizes, inside native iOS 26 system chrome.

## ADDED Requirements

### Requirement: Always dark on iOS
The iOS app SHALL always use a dark appearance, whatever the system appearance is, including in sheets, menus, alerts and pickers.

#### Scenario: System in light mode
- **WHEN** iOS is set to Light appearance and the app is opened
- **THEN** every Arc screen, sheet and menu is drawn with dark colors

### Requirement: Shared design tokens
The iOS app SHALL use the same color tokens as the Mac app: background surfaces, borders, primary, secondary and tertiary text, the indigo accent, and the status and priority colors. A token change SHALL apply to both apps from one definition.

#### Scenario: Accent changes on both platforms
- **WHEN** the accent token value is changed
- **THEN** both the Mac and iOS builds use the new accent without a per-platform edit

### Requirement: Shared glyphs
Status and priority glyphs SHALL be the same shapes and colors as on the Mac, and SHALL be used everywhere a status or priority appears on iOS, including menus and pickers.

#### Scenario: Status menu shows glyphs
- **WHEN** the user opens the status menu for a ticket
- **THEN** each status option shows its Arc glyph next to its name

### Requirement: Touch-sized typography and targets
The iOS app SHALL use the system font with Dynamic Type. List rows SHALL stay compact, but no interactive control SHALL have a hit target smaller than 44 by 44 points.

#### Scenario: Larger text
- **WHEN** the user's text size is set to an accessibility size
- **THEN** ticket titles grow and wrap instead of truncating to an unreadable width

### Requirement: Native chrome
Navigation bars, toolbars, tab and search bars, sheets, menus and pickers SHALL be the standard iOS 26 system components with their Liquid Glass styling, tinted with the Arc accent. Arc tokens SHALL style content areas, not replace system chrome.

#### Scenario: Navigation bar
- **WHEN** the user scrolls a ticket list
- **THEN** the navigation bar behaves like the system's, including large-title collapse and glass material

### Requirement: Markdown styling parity
Rendered Markdown on iOS SHALL use the same styles as the Mac for headings, code blocks with syntax highlighting, block quotes, tables, links and ticket identifiers, scaled to the iOS type size.

#### Scenario: Code block
- **WHEN** a description contains a fenced Swift code block
- **THEN** it renders on iOS with the same highlighting colors and code background as on the Mac
