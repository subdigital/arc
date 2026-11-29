# Task 2.5: signed Development verification on two Macs

This is a manual projects-and-tickets test of `TrackerSyncWorker.syncOnce()` and `CloudKitTrackerSyncTransport`, **not** the create-only preview or an enrollment path for real trackers. Each worker command runs one headless pass and exits. In this matrix, “offline” means CLI writes while no disposable worker is running; it does **not** exercise CloudKit network failure or change host connectivity. Leave other apps running.

Use the same source revision, configured container and signed-in iCloud account on both Macs, with an already installed and valid **local** Apple Development identity and provisioning profile on each Mac. Do not copy signing or account credentials. Only share the new tracker UUID and synthetic verification IDs/results. Do not run the normal app entry point for this test, deploy a schema, open either normal or preview database, or use real tracker content. First writes of the tracker record types may be discovered by CloudKit in **Development**; this runbook does not deploy or manage schema. If CloudKit reports an entitlement, schema, account, or zone error, stop and record it rather than switching environment or deploying anything.

## 1. Build and prepare

On **both Macs**, in a dedicated shell from the Arc repository root, build/sign at a new temporary path (requires `jq`, Xcode tools, and the usual local `.local/signing.env` or equivalent shell configuration described in the README):

```sh
set -eu
. scripts/signing.sh
ARC_DEVELOPMENT_SIGNING=cloudkit
arc_configure_development_signing
swift build
BIN="$(swift build --show-bin-path)"
BUILD_DIR="$(mktemp -d "${TMPDIR%/}/arc-tracker-build.XXXXXXXX")"
APP="$BUILD_DIR/Arc-Tracker-Test.app"
arc_assemble_app "$BIN" "$APP"
arc_sign_app "$APP" "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE"
codesign --verify --deep --strict "$APP"
codesign -d --xml --entitlements - "$APP" 2>/dev/null \
  | /usr/bin/plutil -extract 'com\.apple\.developer\.icloud-container-environment' raw -o - - \
  | grep -x Development
```

On **A only**, run `SESSION="$(/usr/bin/uuidgen)"; printf '%s\n' "$SESSION"`. On **B**, set `SESSION` to exactly that printed UUID. Then on **both Macs**:

```sh
: "${SESSION:?Use the new shared tracker UUID}"
SCRATCH="${TMPDIR%/}/arc-tracker-development-$SESSION"
mkdir -m 700 "$SCRATCH"  # must succeed; do not reuse a directory
DB="$SCRATCH/tracker.sqlite"
unset ARC_SYNC_PREVIEW_SESSION
export ARC_DB_PATH="$DB" ARC_NO_NOTIFY=1
harness() { ARC_DB_PATH="${DB:?}" "$APP/Contents/MacOS/ArcApp" --tracker-sync-development "$1" "$SESSION"; }
arc_test() { ARC_DB_PATH="${DB:?}" ARC_NO_NOTIFY=1 "$APP/Contents/Helpers/arc" "$@"; }
inspect() { /usr/bin/sqlite3 -readonly "${DB:?}" "$1"; }
```

Run `harness create` on **A**, then `harness join` on **B**. Both should print `Prepared ArcTrackerDevelopmentTest-<UUID>; no sync worker is running.` The first command refuses to reuse an existing zone; the second only looks up that private zone and cannot create it under another account. Each requires an empty private scratch directory and binds its new SQLite file to the Development container, account, tracker and setup role (`seed` on A, `joiner` on B). Resume uses only `harness sync` and refuses a mismatched account, container, tracker, preview binding, or a missing or invalid role. Do not use `open -a` or the app watcher; always invoke the signed executable with the harness flag. If preparation was interrupted or the scratch database was created before roles were recorded, start over with a fresh UUID and fresh directories rather than salvaging or repurposing a database.

## 2. Write with no worker; reconnect and verify numbers and UUID links

On **A**:

```sh
arc_test project create 'Task25 A'
arc_test create --project 'Task25 A' --title 'Task25 A ticket' --json | jq -e '.identifier == "TEMP-1"'
A_ID="$(inspect "SELECT id FROM ticket WHERE title = 'Task25 A ticket';")"
test -n "$A_ID"
printf '%s\n' "$A_ID"
```

On **B**, set `A_ID` to that synthetic ticket UUID, then:

```sh
: "${A_ID:?Use the synthetic ticket UUID from Mac A}"
LINK="[Ticket](arc://ticket/id/$A_ID)"
arc_test project create 'Task25 B'
arc_test create --project 'Task25 B' --title 'Task25 B ticket' --description "$LINK" --json \
  | jq -e '.identifier == "TEMP-1"'
```

On both, before starting either worker, confirm the alias identifies that Mac’s own ticket and that two writes are pending:

```sh
arc_test show temp-1 --json | jq '{identifier,title,project}'
test "$(inspect 'SELECT count(*) FROM tracker_sync_outbox;')" = 2
```

Run `harness sync` on both Macs (start the first pass on both around the same time). Only A can create the initial ARC counter. If B reaches numbering before the counter exists, its ticket stays pending as `TEMP-1` until a later pass can assign an ARC number. Once both return, run `harness sync` again on **each** to receive changes written by the peer. A return indicates one pass, not convergence; if the feed is still catching up, repeat one pass per Mac up to three more times before recording failure. Log nonzero exits; a single transient CloudKit error may be retried with `harness sync` only. On **both Macs**:

```sh
arc_test project list --json | jq -e 'map(.name) | sort == ["Task25 A","Task25 B"]'
arc_test list --all --json | jq -e 'map(.identifier) | sort == ["ARC-1","ARC-2"]'
A_ARC="$(arc_test list --all --json | jq -er '.[] | select(.title == "Task25 A ticket") | .identifier')"
B_ARC="$(arc_test list --all --json | jq -er '.[] | select(.title == "Task25 B ticket") | .identifier')"
LINK="[Ticket](arc://ticket/id/$A_ID)"
arc_test show "$B_ARC" --json | jq -e --arg link "$LINK" '.description == $link'
test "$(inspect "SELECT prefix || '-' || number FROM ticket WHERE id = '$A_ID';")" = "$A_ARC"
inspect 'SELECT prefix, number, id, title FROM ticket ORDER BY number;'
```

Compare the printed number/UUID pairs across Macs. Run this on **A** (use `$B_ARC` instead on **B**):

```sh
arc_test show local:temp-1 --json | jq -e --arg key "$A_ARC" '.identifier == $key'
```

This checks that the Markdown is carried byte-for-byte and its UUID resolves to the same promoted ticket on both Macs, even on B where `TEMP-1` resolves to a different ticket. It does not launch or click through the signed UI; local `AppModelTests.copiedMarkdownLinkSurvivesPromotionAndNeverRoutesToAnotherDevicesAlias` covers rendering/navigation separately.

## 3. Exchange edits, then recover a same-field conflict

On **A** (no worker running):

```sh
arc_test project update 'Task25 A' --description 'Synthetic project edit from A'
arc_test update "$A_ARC" --title 'Task25 A renamed'
harness sync
```

On **B**, make a disjoint edit from its earlier baseline before its next pass:

```sh
arc_test update "$A_ARC" --description 'Synthetic independent edit from B'
harness sync
```

Run `harness sync` on **A**, and on **both** verify the merged ticket and project:

```sh
arc_test show "$A_ARC" --json \
  | jq -e '.title == "Task25 A renamed" and .description == "Synthetic independent edit from B"'
arc_test project list --json \
  | jq -e 'any(.[]; .name == "Task25 A" and .description == "Synthetic project edit from A")'
```

On **B**, write a conflicting title but do **not** sync yet. On **A** write the competing title and publish it, then run `harness sync` on **B**:

```sh
# B first
arc_test update "$A_ARC" --title 'Synthetic B title draft'
# A next
arc_test update "$A_ARC" --title 'Synthetic A winning title'
harness sync
# B last
harness sync
arc_test show "$A_ARC" --json | jq -e '.title == "Synthetic A winning title"'
EDIT_CONFLICT="$(arc_test sync conflicts --json | jq -er --arg id "$A_ID" \
  '.[] | select(.entityId == $id and .reason == "concurrent_edit") | .id')"
arc_test sync conflicts show "$EDIT_CONFLICT" --json | jq -e '.localFields.title == "Synthetic B title draft"'
```

Run each labeled subset on its named Mac, not the entire block on one Mac. Each CLI invocation is a fresh process, and each `harness sync` restarts the worker against the same DB and cursor.

## 4. Propagate a tombstone and recover a stale draft after restart

On **B**, write a draft while its worker is stopped. On **A**, publish the delete before running **B** again:

```sh
# B first
arc_test update "$A_ARC" --description 'Synthetic B draft after deletion'
# A next
arc_test delete "$A_ARC" --yes
harness sync
# B last
harness sync
harness sync  # restart against the same DB; the deleted UUID must not return
```

On **both** verify the ticket is absent and the tombstone baseline is durable:

```sh
if arc_test show "$A_ARC" --json; then exit 1; fi
arc_test list --all --json | jq -e --arg key "$B_ARC" 'map(.identifier) == [$key]'
test "$(inspect "SELECT count(*) FROM tracker_sync_baseline WHERE entity_kind = 'ticket' AND entity_id = '$A_ID' AND fields IS NULL;")" = 1
```

On **B**, recover the stale draft with new CLI processes:

```sh
DELETE_CONFLICT="$(arc_test sync conflicts --json | jq -er --arg id "$A_ID" \
  '.[] | select(.entityId == $id and .reason == "remote_delete") | .id')"
arc_test sync conflicts show "$DELETE_CONFLICT" --json \
  | jq -e '.localFields.description == "Synthetic B draft after deletion"'
```

On **A**, verify the local alias did not switch targets and neither allocator reuses its deleted number:

```sh
if arc_test show local:temp-1 --json; then exit 1; fi
arc_test create --project 'Task25 A' --title 'Task25 A replacement' --json | jq -e '.identifier == "TEMP-2"'
harness sync
arc_test show local:temp-2 --json | jq -e '.identifier == "ARC-3"'
```

On **B** run `harness sync` and confirm `arc_test show ARC-3 --json | jq -e '.title == "Task25 A replacement"'`. Keep evidence in the scratch directory or a private test log: pass/fail per step, synthetic UUID/number pairs, conflict reasons/drafts, and any retry count. Redact account or signing details from diagnostics. No process remains to stop. Remove only the new local scratch/build directories when evidence is no longer needed. The harness has no cloud deletion command; leave the identified disposable private zone alone for review and use a fresh UUID for a new run.

## Evidence before signed verification

Local tests exercised the disposable path and preview guards, binding on a fresh store, TEMP allocation and capture after reopening without a runner, and wrong-container rejection. The harness role regression tests reopen both roles: the seed can create the counter, the joiner's ticket waits until a counter exists, and a scratch database without a role is rejected. Fixture tests cover worker exchange/races, UUID Markdown navigation, conflict and tombstone recovery. A bare app launch with the harness flag and a valid scratch path exited on the signing guard without creating a DB. After the role fix, the focused Swift run passed 22 tests and the full Swift run passed 323. The earlier signing script tests passed. The signed matrix result is recorded below.

## Signed Development result — 2026-11-25

Passed using the primary Mac and Icarus, a verified Apple Development-signed app bundle, and separate disposable SQLite databases in private zone `ArcTrackerDevelopmentTest-35C0E443-8C75-4D63-A0EF-0C1D2D1CBA3A`. No normal tracker database or Production schema was used.

- Both Macs created their own `TEMP-1` with the workers stopped, then converged on `ARC-1` and `ARC-2` with separate local aliases. Icarus received the UUID-backed Markdown link verbatim and resolved its UUID to the promoted ticket; the local AppModel test separately verified navigation.
- A project edit reached Icarus, and independent title/description edits merged on both Macs. Icarus recovered the losing title through the CLI after a same-field conflict.
- A delete reached Icarus without resurrecting the ticket on a fresh worker invocation. CLI recovery returned the stale description, the deleted local alias did not retarget, and the next ticket was `ARC-3` on both Macs.

This run used headless one-shot sync passes with the workers stopped during offline writes. It did not disable networking, click through the signed UI, or exercise Production enrollment.

## Task 4.2 local evidence and remaining signed checks

The [disposable Development UI](../../../README.md#full-tracker-sync-in-signed-development-disposable-data-only) uses a new `ArcTrackerDevelopmentUI-<UUID>` zone; it does not reopen the databases or zones from the headless matrix above. Fixture tests cover explicit seed and join, manual pause across restart, sign-out and original account recovery, switches before upload commit and after commit but before receipt, SQLite rollback on invalidation, and stale attachment download rejection even after returning to the original account. No live CloudKit account, database, or second Mac was used for those tests.

Before release, verify in the signed Development matrix that the UI can create, join, and read the private zone by addressing requests to the explicit bound account owner. Confirm that CloudKit does not redirect requests to a replacement account. Exercise account-change notifications with work in flight, including asset reads and writes, and confirm recovery on the original account. Do not fall back to the current-user zone alias if explicit-owner addressing fails. A write already committed in the original private zone may be discovered on a later pass; the invalidated worker must not acknowledge it locally.

## Task 4.3 partial signed result — 2026-11-27, Artemis only

**Seed passed; join failed closed on a live CloudKit owner mismatch. Task 4.3 remains open.** The current workspace was built in debug configuration and assembled in a fresh temporary directory. `codesign --verify --deep --strict` passed; the leaf authority was Apple Development and the iCloud environment entitlement was `Development`. Both independent SQLite files were created in private temporary directories on Artemis (macOS 27.0.1) for the same account/container and fresh private zone `ArcTrackerDevelopmentUI-67CE3CC2-179C-4CFA-80D5-FD249CEB9F25`. Icarus was offline and was not used. No normal or preview database, account or network settings, other apps, or Production schema were touched. An earlier `create` preflight used a separate fresh private zone, `ArcTrackerDevelopmentTest-567F81CC-6535-4E07-823B-42BB745AAE79`, and did not upload tracker data.

| Case | Observed result |
| --- | --- |
| Seed/full graph | **Pass on source.** Phase `seeded`, empty outbox, and 14 acknowledged live records: 1 project, 3 tickets, 1 milestone, 1 label, 2 assignments, 2 comments, 1 relation, and 3 attachments (link, text file, image). The fixture included a ticket parent/child, a comment/reply, a blocks edge, milestone membership, a synthetic imported `FIC-37`, and UUID-backed image and ticket links. |
| Live join/owner | **Fail closed.** The joiner looked up the zone and fetched the completed seed marker, and reached `joining`. The first change-feed pass exited 1 with `Invalid tracker record revision or payload.` A restarted pass also reported `Invalid tracker number counter.` Temporary diagnostics on the unchanged receipt predicates showed, for rejected label, comment, and milestone records, matching record/zone names and types, present revision tag and payload, but a returned `ownerName` equal to `CKCurrentUserDefaultName`, not the explicit account record name in the request. The join store stayed in `joining` with empty tracker tables, inbox and outbox. No alias fallback or validation change was used. This distinguishes the successful explicit-owner zone create/lookup and point operations from the incompatible zone-change receipts. |
| On-demand bytes | **Pass on seed store only.** With the original attachment directory moved aside and no cache, opened file metadata by stable UUID. Live point reads fetched CloudKit assets into a new verified cache. `cmp` matched the 25-byte text and 69-byte PNG to the originals; `sips` decoded the PNG as 1×1. SHA-256: text `1ffd3c25228117b35f8a63e7ba25c791c0ff687b35d3bd6d9497050ebb2ad4d7`, PNG `b4fd7df49b4d0a31eda1f090f963b363da8faca7cee89411362e0cea2b4b027c`. |
| Embedded image | **Partial.** The source Markdown retained `arc://attachment/DA0013E4-5201-4B44-B864-FE3D154AD7C8` and that UUID fetched the matching PNG. The app's Markdown resolver could not get a running sync session because the same receipt check failed; no joined-device or rendered-image pass. |
| Worker-stopped write/restart | **Partial.** With no worker running, the enrolled source issued `TEMP-1` for a new synthetic ticket. A restarted one-shot worker hit the feed error; `local:temp-1` still resolved and one outbox entry remained. This did not interrupt network connectivity or demonstrate subsequent promotion. |

### Reproduce the Artemis subset

Use the signed **debug** build procedure in §1 above with a new temporary `BUILD_DIR` and `APP`. Also verify the authority with `codesign -dvv "$APP" 2>&1 | grep '^Authority=Apple Development'`. The full-tracker headless commands require this signing and use the disposable Development UI store and its zone, not the older `create`/`join` harness. Start with a new UUID and private directory. On two Macs, do not move or copy the source store; initialize the join directory independently on the other Mac. On one Mac only, the commands below park each entire store (including sidecars) outside the required canonical scratch path **after** each one-shot command has exited; they never reuse the same SQLite file for both roles.

```sh
set -eu
umask 077
SESSION="$(uuidgen)"
SCRATCH="${TMPDIR%/}/arc-tracker-development-$SESSION"
DB="$SCRATCH/tracker.sqlite"
mkdir -m 700 "$SCRATCH"
unset ARC_SYNC_PREVIEW_SESSION
h() {
  action="$1"; shift
  ARC_DB_PATH="${DB:?}" ARC_NO_NOTIFY=1 "$APP/Contents/MacOS/ArcApp" \
    --tracker-sync-development "$action" "$SESSION" "$@"
}
a() { ARC_DB_PATH="${DB:?}" ARC_NO_NOTIFY=1 "$APP/Contents/Helpers/arc" "$@"; }
q() { /usr/bin/sqlite3 -readonly "${DB:?}" "$1"; }

h full-prepare
a project create 'Artemis 4.3 fixture' --description 'Synthetic tracker projection'
a milestone create 'Artemis 4.3 fixture' Beta --target 2026-12-31
a create --project 'Artemis 4.3 fixture' --title 'Fixture parent' --milestone Beta --label fixture --priority high
a create --parent ARC-1 --title 'Fixture child' --label fixture
a create --project 'Artemis 4.3 fixture' --title 'Fixture survivor'
a comment ARC-1 --agent QA 'Fixture comment'
a comment ARC-1 --agent QA 'Fixture reply'
a relate ARC-1 blocks ARC-2
a attach ARC-1 --url 'https://example.invalid/task43' --title 'Fixture link'
printf 'Task 4.3 synthetic bytes\n' > "$BUILD_DIR/fixture.txt"
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQKlgAAAICATvsMZESAAAAAElFTkSuQmCC' \
  | /usr/bin/base64 -D > "$BUILD_DIR/fixture.png"
a attach ARC-1 --file "$BUILD_DIR/fixture.txt"
a attach ARC-1 --file "$BUILD_DIR/fixture.png"
PARENT="$(q "SELECT id FROM ticket WHERE title='Fixture parent';")"
CHILD="$(q "SELECT id FROM ticket WHERE title='Fixture child';")"
FILE="$(q "SELECT id FROM attachment WHERE title='fixture.txt';")"
IMAGE="$(q "SELECT id FROM attachment WHERE title='fixture.png';")"
test -n "$PARENT" && test -n "$CHILD" && test -n "$FILE" && test -n "$IMAGE"
a update ARC-1 --description "![Fixture pixel](arc://attachment/$IMAGE) [Fixture child](arc://ticket/id/$CHILD)"
# Only on this newly created disposable fixture, set reply and simulated import fields not exposed in the CLI.
/usr/bin/sqlite3 "${DB:?}" "
  UPDATE comment SET parent_id=(SELECT id FROM comment WHERE body='Fixture comment') WHERE body='Fixture reply';
  UPDATE ticket SET prefix='FIC', number=37, external_id='linear:issue:synthetic-task43' WHERE id='$PARENT';
  INSERT INTO import_record VALUES ('linear:issue:synthetic-task43', 'ticket', '$PARENT', 'local-only-synthetic', 1);"
h full-seed
q 'SELECT phase FROM tracker_sync_enrollment;'
q 'SELECT entity_kind,count(*) FROM tracker_sync_baseline WHERE fields IS NOT NULL GROUP BY entity_kind ORDER BY entity_kind;'

mv "$SCRATCH" "$BUILD_DIR/source-store"
mkdir -m 700 "$SCRATCH"
h full-prepare
test "$(q 'SELECT count(*) FROM project;')" = 0
# Record the exit and message; do not try an owner alias if it fails.
if h full-join; then printf 'Join returned success\n'; else printf 'Join exit: %s\n' "$?"; fi
q 'SELECT phase FROM tracker_sync_enrollment; SELECT count(*) FROM project; SELECT count(*) FROM tracker_sync_inbox;'
mv "$SCRATCH" "$BUILD_DIR/join-store"
mv "$BUILD_DIR/source-store" "$SCRATCH"

mv "$SCRATCH/attachments" "$BUILD_DIR/source-original-attachments"
test ! -e "$SCRATCH/attachments"
DESCRIPTION="$(q "SELECT description FROM ticket WHERE id='$PARENT';")"
IMAGE_FROM_MARKDOWN="$(printf '%s' "$DESCRIPTION" | sed -E 's|.*\(arc://attachment/([^)]*)\).*|\1|')"
test "$IMAGE_FROM_MARKDOWN" = "$IMAGE"
h full-open-file "$FILE"
if h full-open-image "$IMAGE_FROM_MARKDOWN"; then printf 'App resolver succeeded\n'; else printf 'App resolver exit: %s\n' "$?"; fi
h full-open-file "$IMAGE_FROM_MARKDOWN"
TEXT_CACHE="$(find "$SCRATCH/attachments/synced/$FILE" -type f -name fixture.txt)"
PNG_CACHE="$(find "$SCRATCH/attachments/synced/$IMAGE" -type f -name fixture.png)"
cmp "$BUILD_DIR/fixture.txt" "$TEXT_CACHE"
cmp "$BUILD_DIR/fixture.png" "$PNG_CACHE"
sips -g pixelWidth -g pixelHeight "$PNG_CACHE"

a create --project 'Artemis 4.3 fixture' --title 'Offline queued Artemis fixture' --json | jq -e '.identifier == "TEMP-1"'
if h full-sync; then printf 'Restart returned success\n'; else printf 'Restart exit: %s\n' "$?"; fi
a show local:temp-1 --json
q 'SELECT count(*) FROM tracker_sync_outbox;'
```

Stop on any entitlement/account error; do not switch accounts to continue this subset. Keep scratch evidence private and remove only the new local disposable directories when no longer needed. No worker stays running. Leave the identified Development zones alone; start any repeat with a new UUID.

## Task 4.3 receipt fix rerun — 2026-11-27, Artemis only

**Seed, join, graph comparison, and on-demand file/Markdown image resolution passed on the same host. Task 4.3 remains open.** A fresh debug bundle passed `codesign --verify --deep --strict`, reported Apple Development authority and the `Development` CloudKit environment. The run used two independently prepared disposable SQLite stores and a new private custom zone, `ArcTrackerDevelopmentUI-13209918-0977-4CF0-AF6A-433557F534AF`. The source store was moved aside only after `full-seed` exited; the joiner started with zero projects and did not copy any source files. No normal or preview database, default zone, Production, actual account switch, Icarus, or other app was used.

| Case | Observed result |
| --- | --- |
| Full seed and fresh join | `full-seed` and `full-join` both exited 0 (`seeded` and `joined`) with matching seed IDs and empty inboxes and outboxes. Both had 14 baseline records: 1 project, 3 tickets, 1 milestone, 1 label, 2 assignments, 2 comments, 1 relation, and 3 attachments. A sorted comparison matched all baseline keys, revision tags, and JSON fields. |
| Materialized graph | Read-only SQLite comparison matched all synced row fields (normalizing timestamp storage); `integrity_check` returned `ok` and `foreign_key_check` found no violations on either store. This included the parent/child, comment/reply, directed `blocks` edge, milestone and label assignments, and all link/file metadata. The relation row's local UUID and local attachment paths were excluded, not their synced identities or fields. `arc show FIC-37 --json` found the imported parent, with its external ID retained in SQLite. Local `import_record` bookkeeping stayed on the source. Joined Markdown retained both UUID references verbatim; its ticket UUID matched the materialized `ARC-2`. |
| Uncached asset and Markdown image | There was no join-side attachment directory after join. `full-open-file` returned the 25-byte text file (SHA-256 `1ffd3c25228117b35f8a63e7ba25c791c0ff687b35d3bd6d9497050ebb2ad4d7`). With no PNG cache entry, `full-open-image` passed the attachment UUID from the joined Markdown through the running session's `AppModel` resolver and decoded the 69-byte PNG (SHA-256 `b4fd7df49b4d0a31eda1f090f963b363da8faca7cee89411362e0cea2b4b027c`). `cmp` matched both new cache files to the original fixture bytes, and `sips` reported 1×1 pixels. This exercised resolution and decoding, not a rendered UI click-through. |

The transport accepts `CKCurrentUserDefaultName` only as a receipt owner for explicitly scoped private reads. It still checks the exact zone, record name and type, and revalidates the bound account and fence before handing out results. Requests and writes remain explicitly addressed. The Xcode 27 SDK exposes read-only `CKRecord.recordID` and `recordChangeTag`; `encodeSystemFields(with:)` archives both, not a separately transferable tag. `.ifServerRecordUnchanged` requires the fetched tag, and the SDK has no supported way to move an alias-bearing record's tag to a new explicit-owner record. Completing the live seed marker exercised the safe path: an explicit-owner point fetch supplied the expected tag for the atomic conditional save. If that fetch ever returns the alias instead, the transport stops before the write; it does not retarget the record, fabricate a tag, or relax the save policy. No additional policy or harness guard change was needed for this rerun.

**Remaining live gate:** run the signed two-Mac matrix, including uncached file opens and rendered embedded images through the signed UI, offline/restart convergence, edit conflict recovery, and cascading deletes. Live sign-out/account changes with in-flight record and asset I/O and original-account recovery remain untested. The same-host pass and fixture coverage do not satisfy those checks or authorize Production or real-data enrollment.

## Task 4.3 signed two-Mac headless attempt — 2026-11-27

**Artemis seeded; Icarus resolved an iCloud account but failed closed before enrollment. Task 4.3 remains open.** Artemis (macOS 27.0.1) reached Icarus (macOS 27.2.1) via `icarus.local` using strict SSH host-key verification. The SSH user was `ben`; the `ficklebot-worker` console session was not used. A fresh Apple Development-signed debug app bundle was the only artifact transferred. On both Macs, `codesign --verify --deep --strict` passed, the leaf authority was Apple Development, the CloudKit environment entitlement was `Development`, and the `ArcApp` and `arc` binary SHA-256s matched. No credential or database was transferred.

| Case | Observed result |
| --- | --- |
| Artemis source | `full-prepare` created a new private disposable store, and `full-seed` exited 0 in `ArcTrackerDevelopmentUI-C1F9A010-3446-48FA-9BA1-22B9279E3DE1`. The full synthetic graph from the procedure above included the imported `FIC-37` parent, ticket and comment hierarchies, a blocks edge, milestone and label assignments, a link, two files, and UUID-backed Markdown. The store ended `seeded` with 14 live baselines (1 project, 3 tickets, 1 milestone, 1 label, 2 assignments, 2 comments, 1 relation, 3 attachments) and empty inbox and outbox. |
| Icarus signed peer | `full-prepare` exited 0 with an independently initialized empty store. `full-join` exited 1: `Tracker verification stopped: retryable(retryAfter: Optional(3.0))`. In this code path, the initial `CKContainer.accountStatus() == .available` and non-alias `userRecordID()` lookup must have succeeded before a CloudKit error can be translated to this transport error. The result does **not** identify the underlying CloudKit error, establish that the peer is on the source's account, or demonstrate access to the source's private zone/seed. |
| Fail-closed check | Read-only SQLite inspection before and after the failed join found no enrollment row, zero projects, tickets, baselines, inbox or outbox entries, and no attachment directory. `integrity_check` returned `ok` and `foreign_key_check` returned no rows. There was no retry or fallback, and no subsequent CloudKit test ran. The normal and preview databases and the default CloudKit zone were not used, no account or network setting changed, and no Production schema operation was attempted. |

**Remaining after this attempt:** complete the two-Mac join and headless matrix, then verify the signed UI and live account changes. See the resumption below.

## Task 4.3 signed two-Mac resumption — 2026-11-28 UTC

**Signed two-Mac headless matrix passed; Task 4.3 remains open for the signed UI and live account-change cases.** The run resumed the original `C1F9A010-3446-48FA-9BA1-22B9279E3DE1` session with the original Apple Development-signed bundles. Their strict signatures, `Development` entitlement and matching `ArcApp`/`arc` binary hashes were verified. Icarus was reached via `icarus.local` with strict SSH host-key verification, `HostKeyAlias=100.82.22.61` and `IdentityAgent=SSH_AUTH_SOCK`. The session ran as `ben` over SSH only. The `ben` GUI domain existed, but `ficklebot-worker` owned the console; no graphical app was launched and no desktop, account, network, or permission settings were changed. No normal or preview database, default CloudKit zone, or Production schema was used.

| Case | Observed result |
| --- | --- |
| Effective account | **Match.** Before retrying join, a separately signed, read-only probe used the same bundle/container identifiers and Development environment on each host. The probes queried the currently effective account; their one-time keyed comparison also matched the disposable source store's enrollment. Only the match result was reported; no account identifier was printed or transferred. This verified the `ben` SSH context, not the GUI context. |
| Join and prior diagnostic | **Pass.** The existing Icarus store was still empty. One `full-join` invocation at 01:02:34 UTC exited 0 and materialized the graph with empty inbox and outbox. The two earlier attempts had both exited 1 with `retryable(retryAfter: Optional(3.0))`. A narrow unified-log query for the earlier disposable executable returned no underlying `CKError` code. The new attempt produced no such error; the earlier cause remains unknown. No alias fallback or fence change was used. |
| Baselines and materialized graph | **Pass.** The enrollment phases were `seeded`/`joined` with the same seed ID. All baseline identities, revision tags and decoded JSON fields matched, as did 14 materialized records: 1 project, 3 tickets, 1 milestone, 1 label, 2 label assignments, 2 comments, 1 relation and 3 attachments. The comparison normalized floating-point representations and excluded only the local relation row UUID and local attachment paths. Both stores passed `integrity_check` with no foreign-key violations. This included `FIC-37` with its synthetic external ID, ticket parent/child and comment/reply, milestone membership, the directed `blocks` edge, link/file metadata and both stable UUIDs in Markdown. Import bookkeeping remained source-only. |
| On-demand file and Markdown image | **Pass headless on Icarus.** There was no attachment directory after join. `full-open-file` fetched the 25-byte text, and `full-open-image` resolved the attachment UUID extracted from the joined ticket's Markdown through `AppModel`, fetched the uncached 69-byte PNG and decoded it. Both fetched files matched the source fixture byte-for-byte; `sips` reported a 1×1 PNG. This did not render a window or open a file in the desktop UI. |
| Worker-stopped writes and restart | **Pass.** Each Mac wrote its own `TEMP-1` with no sync process running and verified one durable outbox entry. Concurrent one-shot worker starts followed by one more pass per Mac drained the queues. Both Macs agreed on `ARC-4` for Icarus (`7E027A43-3675-4B49-81B2-F032F44BA953`) and `ARC-5` for Artemis (`83E175FF-9D74-4C71-AA20-2536AE4C462E`); each `local:temp-1` still resolved to its own promoted ticket. Networking was not interrupted. |
| Edits and conflict recovery | **Pass.** Both stores received the project edit and merged the source's title change with Icarus's independent description edit on `ARC-2`. The source's competing title on `FIC-37` won; a fresh Icarus CLI process recovered the losing peer title in a `concurrent_edit` conflict. |
| Cascade and stale draft after restart | **Pass.** The source deleted `FIC-37` while Icarus held an unsynced description draft. After two fresh passes on Icarus, both stores retained eight tombstones (ticket, two comments, one relation, one label assignment, three attachments). The child survived with its parent cleared and unrelated rows remained. No deleted ticket returned, the queues were empty, integrity and foreign keys checked cleanly, and the Icarus CLI recovered the stale description in a `remote_delete` conflict. |

### Remaining signed UI check on Icarus

From a Terminal window already open in `ben`’s own foreground desktop, run the following. Do not run this through SSH, `open -a`, another user’s desktop, or the normal app entry point. The existing disposable store is already joined, so do not seed, join again, or recreate its directory. After the cascade, a new 43-byte text file and 32×32 PNG were attached to the surviving synthetic `ARC-3` and synced to Icarus; neither had a local cache entry there at the end of the headless run.

```sh
SESSION=C1F9A010-3446-48FA-9BA1-22B9279E3DE1
T="$(getconf DARWIN_USER_TEMP_DIR)"
APP="${T%/}/arc-task43-two-mac.rCCKNXFJ/Arc-Tracker-Full-Test.app"
DB="${T%/}/arc-tracker-development-$SESSION/tracker.sqlite"
unset ARC_SYNC_PREVIEW_SESSION
if [ "$(id -un)" = ben ] && [ "$(stat -f %Su /dev/console)" = ben ] &&
   [ -f "$DB" ] && /usr/bin/codesign --verify --deep --strict "$APP"; then
    ARC_DB_PATH="$DB" ARC_NO_NOTIFY=1 "$APP/Contents/MacOS/ArcApp" \
        --tracker-sync-development-ui "$SESSION"
else
    printf '%s\n' 'Stop: use ben’s foreground Terminal and the existing signed disposable bundle and store.' >&2
fi
```

In **Arc → Settings → Sync**, confirm **Active**, **Development · Disposable data only**, and this tracker UUID. Then select `ARC-3` (**Fixture survivor**) in the synthetic project. Confirm the inline Markdown image renders and open `task43-ui.txt` from the attachment list; it should contain `Task 4.3 signed UI uncached synthetic file`. Record the outcome and quit the disposable instance. If the application shows an error, stop and record it without changing accounts or weakening the guards.

**Signed UI result:** The user confirmed on Icarus that the inline image on `ARC-3` rendered and `task43-ui.txt` opened. The separate clipped comment composer was filed as `ARC-124`.

**Still untested:** A separately authorized live sign-out or replacement-account test with record and asset reads/writes in flight. That test must verify the stale worker cannot apply or acknowledge results or redirect work to the replacement account, then confirm original-account recovery. The headless pass does not authorize Production or real-data enrollment.

### Account-change timing rehearsal — same account throughout

On Artemis, the existing CloudKit unified logs showed SDK operation starts and finishes but had no join key for Arc’s notification, lease invalidation, or local publishing decisions. The DEBUG build adds an opt-in `TrackerSyncOrdering` category to the signed disposable Development UI and `full-*` harness only. Start collection before launching the disposable executable:

```sh
/usr/bin/log stream --style compact --predicate \
  'process == "ArcApp" AND subsystem == "com.ficklebits.arc" AND category == "TrackerSyncOrdering"'
```

Use `ARC_TRACKER_SYNC_TRACE_ORDERING=1` on the explicit invocation (otherwise retain the same signing, Development entitlement, and disposable database checks as above). Filter to the launched process’s PID if collecting multiple runs. The new category emits fixed event/type names and transient `lease`, `op`, and `request` UUIDs, not account, tracker, record, filesystem, payload, or error detail. Collect this category only; generic CloudKit logs and the harness’s pre-existing stdout/stderr are not this trace.

| Signed Artemis rehearsal on the existing `13209918-0977-4CF0-AF6A-433557F534AF` disposable joiner | Observed |
| --- | --- |
| Opt-out `full-sync` | No events from that process in the ordering category. |
| Opt-in `full-sync` with a new synthetic 16 MiB attachment | Feed await: 303 ms; cursor/inbox commit and materialization followed. Two record writes awaited 389 and 605 ms; each direct ACK transaction committed about 3 ms after its SDK return. Asset write awaited 2.09 s, then the fenced asset metadata transaction committed about 3 ms later. |
| Opt-in `full-open-file` for the 16 MiB attachment with its source temporarily moved out of the disposable store and no cache | Asset read awaited 780 ms. Cache publication followed about 24 ms later, with matching bytes; the original source was restored. |
| Opt-in `full-sync` with one new synthetic 40 MiB attachment | Asset write awaited 2.65 s; the fenced asset metadata transaction committed about 5 ms later. |

The rehearsal used a fresh locally signed Apple Development debug bundle (`codesign --verify --deep --strict`, Development entitlement). The two new synthetic fixtures remain in the disposable tracker. The rehearsal ended with empty queues, SQLite integrity `ok`, and no foreign-key violations. No account, connectivity, normal/preview database, or Production schema changed. No delays were inserted. No real `CKAccountChanged` event was exercised; the notification/cancellation paths still have fake-transport test coverage only.

Read the trace by matching request entry and return/throw on `request`, then the enclosing `op` and `lease`. `account-notification` marks receipt by Arc; `lease-invalidated` with `notification=true` marks the generation change serialized against commits/cache publication. A notification can arrive while a publication that already holds the fence finishes. An overlapping trial needs `request-enter < lease-invalidated < request-returned/request-threw` for the **same** stale lease and the targeted SDK call. Account checks, staging, sleeps, a post-return fence check, or an outstanding local task do not count. A returned SDK result can contain a per-record failure. An ACK transaction marker shows a commit, not that a particular outbox row was removed; confirm SQLite/cache state separately. A commit/cache publication already complete before invalidation is not made stale retroactively.

**Smallest live trial, only with separate authorization and a usable window:** Start with one fresh synthetic attachment upload on an isolated signed disposable Development store and one sign-out (no replacement account). Capture the trace and pre/post state of that attachment’s staged bytes/metadata, plus the cursor, inbox, and outbox. Count it as an overlap only if the above ordering names `asset-write`; verify that the old lease neither publishes its asset metadata nor ACKs a subsequent record, and that a fresh lease on the original account recovers without duplicate or lost work. The signed UI is needed to verify its cancellation/status transition and resumption; a one-shot harness can show the fence but exits rather than resuming. A sign-out-only trial does not cover replacement-account routing, uncached downloads, or other record-write windows.

**Do not ask for sign-out based on this rehearsal.** Even 40 MiB yielded only one 2.65-second SDK window; notification delivery after user confirmation is not under Arc’s control. Use the smallest genuinely transferring fixture that repeatedly leaves a workable margin on the isolated test host, or leave the live overlap gate open. The async CloudKit convenience APIs used here do not expose transfer progress. API entry/return bounds show that Arc was awaiting CloudKit, not that bytes were on the wire at the notification instant or that the server did or did not commit in the original zone. If a stable useful window or independent transfer evidence is unavailable, report only the observed overlap (or miss), the local fence evidence, and the untested cases.

## Development acceptance closeout

Task 4.3 passes under the amended criteria. The signed Artemis–Icarus results and the user-confirmed rendered image and attachment open establish live Development sync behavior without changing either Mac’s account. Automated coverage in `TrackerSyncSessionTests` and `TrackerSyncFenceTests` establishes account-change fencing for in-flight record and asset work, preservation of pending work, recovery on the original account, and rollback if invalidation precedes a SQLite commit.

Live macOS sign-out, replacement-account I/O, and original-account recovery were **not run**. They are not part of the amended Development or Production acceptance criteria. Production and real-data enrollment remained disabled during Development verification.

## Task 4.4 Production smoke

Passed on Artemis using the Developer ID Release bundle accepted by Apple’s notary service and verified with `stapler`, `codesign`, and Gatekeeper. A Production schema export confirmed ten additive `ArcTracker…V1` record types and the unused `ArcTicketPreviewV1` definition; the existing `Users` type was unchanged. CloudKit schema deployment did not copy Development records.

With a fresh private `ArcTrackerProductionSmoke` zone and separate disposable SQLite stores, the release executable seeded one synthetic project, ticket, and file; joined from an independent empty store; and retrieved all 66 attachment bytes on demand with an exact match. Both SQLite integrity checks passed and foreign key checks were empty. This is a same-Mac Production smoke, not a second two-Mac matrix. No real tracker data was used.

### Production closeout

The notarized batched build passed the disposable Production smoke. It sends up to 25 metadata records per CloudKit lookup/save and retains individual durable acknowledgements. A verified private backup of the real Artemis database and attachments preceded enrollment; the original upload resumed on the batched build and Artemis reported `seeded` with an empty snapshot queue and outbox. The same notarized build was copied to Icarus and passed signature, staple, and Gatekeeper checks. At the operator’s request, the real-data join on Icarus is deferred and was not verified. No account switch or additional real-data migration was performed.
