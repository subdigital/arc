# Proposal

## Why

The two-Mac preview proved that Arc can transfer a CLI-created ticket through a private CloudKit zone. It cannot yet keep a real tracker intact across devices: it only copies new top-level tickets, and offline ticket counters can collide.

## What Changes

- Give new tickets in synced trackers a device-local `TEMP-n` reference and assign a permanent, sequential `ARC-n` on first successful sync. Keep the local alias after promotion. Preserve UUIDs, existing numeric and imported references, and normal sequential allocation when sync is not enrolled.
- Add opt-in, offline-first sync for the entire tracker: projects, tickets and hierarchy, comments and replies, labels and assignments, milestones, relations, links, and uploaded files including embedded Markdown images. Keep window state, layout, and other machine-local UI state out of sync.
- Seed from one existing database; join from an empty database only. Keep local work available when iCloud is unavailable and isolate databases by account.
- Merge independent edits, keep conflicting edits recoverable through the CLI, and prevent stale clients from resurrecting deleted records.
- Finish any Linear import or reset before enrollment. Seed the resulting tracker once, then sync all imported records, relationships, and attachments like native Arc data. Synced trackers do not accept Linear import or reset commands.
- Fetch uploaded attachment bytes on demand. Keep offline uploads staged until confirmed.
- Treat projects-and-tickets sync as an engineering milestone on disposable databases, not a production rollout. No automatic merge of independently populated databases, shared-account collaboration, or offline download guarantee for attachments.

## Capabilities

### New Capabilities

- `ticket-references`: Local temporary handles, permanent sequential assignment, and compatibility.
- `tracker-sync`: Opt-in synchronization, conflict recovery, account isolation, and attachment handling.

### Modified Capabilities

None in the main spec tree. The unarchived `bootstrap-arc-tracker` draft describes sequential IDs; the new reference requirements extend that draft’s rule with a temporary handle before permanent assignment in synced trackers.

## Impact

ArcCore schema, record identity and mutation paths; ArcApp CloudKit lifecycle and attachment loading; CLI/MCP resolution and DTOs; CLI recovery commands; CloudKit Development and Production schemas and signed two-Mac verification. Clients that act on newly created synced tickets must accept local `TEMP-n` handles until a permanent `ARC-n` is available.
