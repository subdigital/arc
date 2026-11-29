# Tasks

## 1. Temporary and permanent references

- [x] 1.1 Replace the preliminary shortcode schema with device-local temp aliases and durable counter state. Test migration from current SQLite fixtures, including preserved numeric and imported keys, links, and the high-water mark after deletion.
- [x] 1.2 Issue TEMP-n transactionally for enrolled databases, including while offline or paused. Test restart, concurrent local writes, local-to-permanent promotion, retained aliases, no alias reuse after deletion, and unchanged allocation with sync off.
- [x] 1.3 Update store resolution, UI navigation and UUID-backed Markdown links, CLI/MCP arguments, DTOs, and documentation. Verify legacy keys and lowercase local TEMP references work across surfaces, and links survive promotion.

## 2. Durable project and ticket sync

- [x] 2.1 Add transactional capture, outbox generations, and remote baseline storage for projects and tickets, without leaking local temporary aliases. Test rollback, writes from separately opened stores, cascades, and inbound apply without upload echo.
- [x] 2.2 Implement the private-zone transport and database-scoped worker, including conditional uploads, token persistence, idempotent replay, pagination, and backoff. Add atomic counter and permanent UUID assignment for first uploads, using the durable seed high-water mark. Test races, lost assignment responses, crash/restart, expired tokens, and newer writes arriving during upload against a fake transport.
- [x] 2.3 Implement three-way merge and tombstones for project/ticket records. Test independent and same-field edits, related field invariants, parent/child reordering, and a stale edit after a cascade deletion. Materialize imported TEMP keys alongside colliding local aliases; verify qualified lookup and fail-closed bare lookup on app, CLI, and MCP paths, including retained aliases after deletion.
- [x] 2.4 Add read-only CLI conflict listing and detail output. Verify it recovers conflicting fields and deleted-ticket drafts without mutating the tracker; document normal reapplication via the edit command.
- [x] 2.5 Verify the projects-and-tickets slice on two signed Macs with disposable databases: create on both while offline, reconnect to distinct permanent numbers, verify local aliases and UUID-backed links, exchange edits, verify tombstones and CLI recovery after restart. Keep real-data enrollment gated.

## 3. Complete tracker coverage

- [x] 3.1 Extend capture, apply, reconciliation, and tombstones to comments/replies, milestones, labels/assignments, relations, and link attachments. Test out-of-order dependencies, cross-store round trips, and cascading deletes; preserve unsynced edits for recovery.
- [x] 3.2 Support one-time Linear import before enrollment. Reject import and reset after enrollment without mutation, including while paused. Verify pre-enrollment import/reset remain usable, the seeded two-store tracker preserves imported references and relationships, and ordinary edits/deletes sync without resurrecting records. Verify coordinated milestone moves stay atomic. Document the workflow; do not sync importer-only metadata or export caches. Attachment bytes are verified in 3.3.
- [x] 3.3 Implement stable file and embedded-image references, staged uploads, asset availability, and verified download on open. Test migrated local paths, offline creation, upload retry, restart with staged files, missing bytes, and online open from the other Mac. Document offline behavior.

## 4. Enrollment, operation, and release gate

- [x] 4.1 Implement resumable seed and join flows for the full tracker. Test joining before seed completion, restart during seed/join, rejection of unrelated nonempty databases, and keeping layout and drafts local. Document backup and enrollment steps.
- [x] 4.2 Expose opt-in and sync status; bind runs and durable state to account, container, environment, and tracker. Test sign-out, same-account resumption, a different account with uploads in flight, and continued local/ad hoc operation. Document pause and recovery.
- [x] 4.3 Verify Development sync on two signed Macs with disposable data: compare synced records and relationships, open attachments and render embedded images, and verify queued changes with the worker stopped, restart, conflicts, and cascades. Verify account-change fencing and original-account recovery with automated tests. Record the live sign-out and replacement-account checks as not run; no live account change is required for Development acceptance.
- [x] 4.4 With explicit release authorization, deploy the additive Production CloudKit schema and smoke-test a notarized build with one disposable ticket and attachment, verifying seed, fresh join, and on-demand file bytes. Signed Development results and automated account-change coverage satisfy the broader behavior checks; no live account switch or full Production matrix is required. After the smoke passes, replace manual enrollment with guided iCloud Sync setup in normal Settings. Automatically verify a local backup before confirming a first upload; discover existing same-account Arc data and download it into a separate database without replacing local data. Resume existing bindings and show progress or an indeterminate phase while syncing. Verify the UI workflow with fixtures and confirm the backed-up Artemis source completes its first upload. The real Icarus join was deferred at the operator’s request; it is not counted as a verified result.
