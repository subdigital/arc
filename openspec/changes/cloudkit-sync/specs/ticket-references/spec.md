# Ticket references

## Purpose

Keep ticket references easy to type while allowing disconnected creation without conflicting permanent numbers.

## ADDED Requirements

### Requirement: Device-local temporary references
A new Arc ticket in a sync-enrolled database SHALL have a private, immutable UUID and a case-insensitive `TEMP-n` reference issued locally without network access. The alias SHALL remain usable only on its issuing Mac, including after permanent assignment, and SHALL NOT be reused for a different ticket.

#### Scenario: Two disconnected Macs create a ticket
- **WHEN** both Macs create a ticket offline and each issues `TEMP-7`
- **THEN** each Mac can use its own `TEMP-7` immediately and does not publish that alias to the other Mac

### Requirement: Disambiguate imported TEMP references
Arc SHALL preserve imported `TEMP-n` keys alongside independently issued local aliases. If both name different tickets, Arc SHALL reject a bare `TEMP-n` lookup or mutation and offer `local:TEMP-n` and `linear:TEMP-n` for explicit resolution. A retained local alias SHALL NOT be silently retargeted after deletion.

#### Scenario: Synced import collides with a local alias
- **WHEN** a synced Linear ticket has the same `TEMP-n` key as a local alias for a different ticket
- **THEN** both identities are preserved, a bare lookup is rejected as ambiguous, and each qualified reference selects only its own namespace

### Requirement: Permanent sequential assignment
On first successful sync, a new Arc ticket SHALL receive one permanent, tracker-wide sequential `ARC-n` reference. Retrying the same UUID SHALL return the same assignment even after a lost response. Assignment order follows successful sync, not creation time.

#### Scenario: Concurrent assignment and retry
- **WHEN** two Macs reconnect together and one retries an assignment whose response was lost
- **THEN** both tickets get distinct permanent numbers and the retry does not consume another number for that ticket

### Requirement: Preserve issued references
Existing numeric Arc and imported references SHALL NOT change during migration or sync. Unenrolled databases SHALL continue issuing permanent `ARC-n` references locally. The shared seed counter SHALL start above all previously issued Arc numbers, including deleted tickets.

#### Scenario: Seed a database after deleting its highest-numbered ticket
- **WHEN** the primary Mac seeds its existing tracker after deleting its most recently numbered ticket
- **THEN** existing references identify the original records and the deleted number is not reassigned

### Requirement: Link identity survives promotion
Arc-created internal ticket links SHALL use the ticket's stable identity rather than its temporary alias. Promotion SHALL update the displayed reference without breaking links or making temporary aliases portable.

#### Scenario: Follow a link made while offline
- **WHEN** a user links a temporary ticket through Arc and later opens the link after both records sync
- **THEN** the link opens the original ticket and displays its permanent reference
