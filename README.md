# Arc

A lightweight native macOS issue tracker for one person and their coding agents.

- **Projects** contain **tickets**; any ticket can have a **parent** (to any depth), so there are no separate epics, tasks or subtasks.
- With sync off, new tickets get sequential identifiers (`ARC-1`, `ARC-2`, …) across all projects. Imported tickets keep their own key (`FIC-123`).
- One local SQLite database is shared by the app and the `arc` command-line tool, so what an agent does shows up in the app within a couple of seconds.
- Agents work through the `arc` CLI, an MCP server (`arc mcp`) or an installable skill.

![arc screenshot](./meta/arc.png)

## Requirements

- macOS 26+
- Swift 6 toolchain (Xcode 26 or newer)

## Build and run

```sh
swift build            # build everything
swift test             # run the test suite
```

The bundle scripts sign ad hoc by default. No Apple Developer account, certificate, or provisioning profile is needed. These builds use the local database without CloudKit:

```sh
scripts/bundle.sh      # assemble and sign build/Arc.app
open build/Arc.app
```

For development, `scripts/dev.sh` watches `Sources/` and `Resources/`, assembles `build/Arc-dev.app` from the latest debug build, and relaunches it after each change. Pointing `/Applications/Arc.app` at that bundle keeps Dock and Finder launches on the current development build:

```sh
ln -sfn "$PWD/build/Arc-dev.app" /Applications/Arc.app
scripts/dev.sh
```

The app remembers the screen you were on, so a change is a short blink. If a build fails, the running app stays up and the errors are printed.

## CloudKit and signing setup

CloudKit is optional for development. To enable it, register your own macOS App ID and iCloud container, enable CloudKit, and install an Apple Development certificate and matching development provisioning profile. Then create an ignored local shell config:

```sh
mkdir -p .local
cp scripts/signing.env.example .local/signing.env
# Edit .local/signing.env with your team, app, and container IDs.
```

The bundle, dev, and release scripts source this file from the repository root. You can also supply the same variables in the environment. Keep certificates, profiles, API keys, and notary credentials out of Git.

### Apple Development build with CloudKit

Set `ARC_DEVELOPMENT_SIGNING=cloudkit`, then run `scripts/bundle.sh` or `scripts/dev.sh`. The scripts discover a matching installed profile unless `ARC_DEVELOPMENT_PROVISIONING_PROFILE` is set. An invalid explicit profile fails instead of falling back. Set `ARC_DEVELOPMENT_SIGNING_IDENTITY` if the default `Apple Development` does not select the intended certificate.

The scripts validate the profile's team, app ID, CloudKit container, environment, expiration, and authorization for this Mac. They generate entitlements and set the bundle's CloudKit container from the same configuration. Normal Arc launches are local; signed Development verification is opt-in. CloudKit failures do not prevent local use.

### Developer ID release and notarization

1. Install your Developer ID Application certificate and set `ARC_RELEASE_SIGNING_IDENTITY` to its name or fingerprint.
2. Run `mise run signing-prepare`. It validates the local profile cache (default: `.local/signing/ArcDeveloperID.provisionprofile`), or copies a matching installed profile. To allow download via your locally authenticated ASC CLI, also set `ARC_RELEASE_PROFILE_NAME` to the name of your active Developer ID profile. The profile must authorize the configured app and container for Production CloudKit.
3. Run `mise run notary-setup` to store credentials in the login keychain. It uses your configured team ID and prompts for an Apple Account email (unless `ARC_NOTARY_APPLE_ID` is set) and app-specific password. Alternatively, store credentials directly with `xcrun notarytool store-credentials` using a local App Store Connect API key. The keychain profile defaults to `ARC_NOTARY`; override it via `ARC_NOTARY_KEYCHAIN_PROFILE`.
4. Run `mise run release`. It builds with the hardened runtime and Production CloudKit entitlements, signs the helper without CloudKit, then notarizes, staples, and verifies the app.

### Two-Mac CloudKit smoke test (experimental)

Use a CloudKit-enabled **Development** build on two Macs signed into the same iCloud account. Use the same UUID (generate it once with `uuidgen`) and a **new, disposable SQLite file on each Mac**. Arc uses a separate private CloudKit zone for that UUID. Don’t use your normal database or real ticket data.

On each Mac, from the directory containing the signed build:

```sh
SESSION='00000000-0000-0000-0000-000000000000'  # replace with your shared UUID
DB="$HOME/arc-smoke-$SESSION/arc.sqlite"
APP="$PWD/build/Arc.app"
open -n -a "$APP" --env "ARC_SYNC_PREVIEW_SESSION=$SESSION" --env "ARC_DB_PATH=$DB"
```

Wait for `Ticket sync preview is ready` in Console (Info level, category `CloudKit`). On the first Mac only, quit the preview app and create a project and ticket:

```sh
ARC_DB_PATH="$DB" "$APP/Contents/Helpers/arc" project create 'CloudKit Smoke Test'
ARC_DB_PATH="$DB" "$APP/Contents/Helpers/arc" create --project 'CloudKit Smoke Test' --title 'Created on Mac A'
```

Relaunch both preview apps with the same environment. The ticket should show up on the second Mac after a polling pass. Restarting the app should not duplicate it. You can also verify with `ARC_DB_PATH="$DB" "$APP/Contents/Helpers/arc" show ARC-1`.

The preview copies new top-level tickets along with their project. It does **not** sync edits, deletes, or related data. Create tickets on only one Mac during a test: independent writes can allocate the same `ARC-n` key. For a fresh test, use a new UUID and new databases.

### Full tracker sync in signed Development (disposable data only)

**Do not use this with a real tracker, import, or backup.** A normal launch never starts a Development worker, and an ad hoc build stays local. [Production enrollment](#production-tracker-backup-and-enrollment) is a separate signed workflow. The Development UI needs a signed Development bundle, a fresh UUID, and a new private directory under `$TMPDIR` on each Mac. Share the UUID with the second Mac, not a copy of the database. Neither preview nor headless verification databases can be reused.

```sh
# Generate once on the source Mac. On the other Mac, set SESSION to that exact UUID.
SESSION="$(uuidgen)"
APP="$PWD/build/Arc.app" # use the actual signed Development bundle path
SCRATCH="${TMPDIR%/}/arc-tracker-development-$SESSION"
mkdir -m 700 "$SCRATCH" # first launch only; must succeed with a fresh directory
unset ARC_SYNC_PREVIEW_SESSION
ARC_DB_PATH="$SCRATCH/tracker.sqlite" "$APP/Contents/MacOS/ArcApp" --tracker-sync-development-ui "$SESSION"
```

Open **Arc → Settings → Sync**. On the source Mac, enter only synthetic data and choose **Seed Disposable Tracker**. Wait for the seed to finish exchanging. From an empty disposable store on the other Mac, choose **Join Disposable Tracker** using the same iCloud account, signed container, and UUID. If the seed isn't ready, retry Join after the source finishes. To reopen, repeat the launch with the same signed build, UUID and path without running `mkdir` again. Normal launches and the CLI do not start the Development worker.

**Pause Sync** is local to the database on this Mac and persists across restarts. Pausing or quitting stops exchange without clearing pending edits, local files, or cloud data. Local edits still work; enrolled databases continue using `TEMP-n` while offline. Choose **Resume Sync** to continue. Arc retries temporary connection failures and pauses when iCloud is signed out. Returning to the original account restores exchange unless you paused it manually. A different account puts the tracker in **Needs Attention**; it never takes ownership of the existing database. To work with another account, use a separate database and tracker UUID. Local or cached file bytes remain available while paused; retry opening uncached files after sync resumes.

If sync needs attention, read the Settings message, correct the cause, and use **Retry** if offered. For an interrupted seed or join, resume the same database and cloud scope. For missing staged bytes, restore them at their original path. Use `arc sync conflicts` for recoverable local drafts. Don't delete zones, reset the sync binding, or use the old preview to clear an error. Preserve a backup and any newer local work before attempting recovery. Signed Development tests verified two-Mac sync and on-demand file and image display. Live iCloud sign-out and original-account recovery remain unverified; see the [verification record](openspec/changes/cloudkit-sync/development-verification.md).

## Data location

The default SQLite database is `~/Library/Application Support/Arc/arc.sqlite`. Uploaded file bytes live in the sibling `attachments` directory. Set `ARC_DB_PATH` to use a different file (both the app and the CLI honor it), which is handy for trying things out:

```sh
export ARC_DB_PATH=/tmp/arc-demo/arc.sqlite
```

## Command-line tool

Install it from the app (Settings → Agents → Install Command Line Tool), or put `.build/debug/arc` / `Arc.app/Contents/Helpers/arc` on your `PATH`.

Ticket references are case-insensitive: `arc-12`, `fic-123`, or just `12` for `ARC-12`. A sync-enrolled database issues new tickets a local `TEMP-n` reference; `temp-1` works in ticket lookups, including after promotion to `ARC-n`, on the Mac that issued it. If an imported key collides with a local alias, use `local:TEMP-1` or `linear:TEMP-1`. The bare key stays ambiguous even after the local ticket is deleted. CLI and MCP results report the current `identifier`, even when the request used a retained alias.

In the app, use **Copy Markdown Link** next to **Copy Ticket ID** in the menu, and paste the link into a description or comment. It uses the ticket’s stable UUID and displays its current reference, including after promotion. Raw `TEMP-n` text and old key-based `TEMP-n` Markdown URLs are not clickable: Arc cannot tell which Mac issued the alias. Existing numeric and imported non-TEMP links still work.

Projects are referred to by name (any case). Statuses are `backlog`, `todo`, `in_progress`, `in_review`, `done`, `canceled` (`"In Progress"` and `in-progress` work too); priorities are `none`, `urgent`, `high`, `medium`, `low`.

```sh
arc project create Website --description "Marketing site"
arc project list
arc project update Website --name Site
arc project archive Site
arc project unarchive Site

arc create --project Site --title "Fix footer" --priority high
arc create --project Site --title "Launch"
arc create --parent ARC-2 --title "Hero image"      # child of ARC-2; the project comes from the parent
arc list --project Site                            # open tickets only
arc list --project Site --status "In Progress"
arc list --all --limit 20                          # include Done and Canceled
arc show ARC-1
arc update ARC-1 --status "In Progress"
arc update ARC-1 --parent none
arc update ARC-1 --waiting-on user                 # needs you: shown as a person badge in the app; --waiting-on none clears it
arc list --waiting-on user                         # everything waiting on you
arc comment ARC-1 --agent Engineer "Parser done, starting tests"
arc create --project Site --title "Fix nav" --label bug --label mobile   # labels are created when first used
arc relate ARC-1 blocks ARC-2                      # blocks, blocked_by, related, duplicate_of, duplicated_by
arc attach ARC-1 --url https://github.com/org/repo/pull/7 --title "PR"
arc attach ARC-1 --file ~/Desktop/screenshot.png   # copied next to the database
arc milestone create Site "Beta" --target 2026-12-31
arc list --project Site --label bug --milestone Beta
arc delete ARC-4 --yes
```

Long text can be piped in with `-`:

```sh
echo "Steps to reproduce..." | arc update ARC-1 --description -
echo "Multi-line note" | arc comment ARC-1 --agent QA -
```

Add `--json` to any data command for machine-readable output. Errors then look like `{"error": {"code": "not_found", "message": "..."}}` on stdout. Exit status is 0 on success, 1 on errors and 64 on usage errors. Run `arc --help` or `arc <command> --help` for every option.

### Recovering sync conflicts

Run `arc sync conflicts` on the Mac that lost the edit, using the same database. It lists saved conflicts, newest first. Run `arc sync conflicts show 1` (substitute the conflict ID from the list) to inspect the displaced local fields. Both commands read only the local database and work offline without iCloud credentials. They do not apply or dismiss conflicts.

If the ticket still exists, verify its current reference with `arc show` before copying back the fields you want with `arc update`. The reference in the conflict is the one recorded when the conflict happened. For example, if the saved fields include a description:

```sh
arc sync conflicts show 1 --json | jq -r '.localFields.description' > recovered-description.md
# Review recovered-description.md before applying it to the live ticket.
arc update ARC-1 --description - < recovered-description.md
```

Use `arc project update` for editable fields on a surviving project. If a ticket was deleted, the saved draft is still available by conflict ID; copy the text you need. Inspecting the draft does not restore the ticket.

## MCP server

`arc mcp` runs a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio. Register it with Claude Code:

```sh
claude mcp add arc -- arc mcp
```

Tools: `list_projects`, `create_project`, `list_tickets`, `get_ticket`, `create_ticket`, `update_ticket`, `add_comment`, `add_relation`, `remove_relation` and `add_link`. Pass the optional `agent` argument to `add_comment` so the UI shows which agent wrote it. There is deliberately no delete tool; agents cancel unwanted work instead.

## Agent skill

The skill (`skills/arc/SKILL.md`) teaches an agent the ticket hierarchy and the workflow: pick up a ticket, set it to In Progress, leave progress comments, finish in In Review or Done.

```sh
arc skill install                  # writes ~/.claude/skills/arc/SKILL.md
arc skill install --dir ./skills   # writes ./skills/arc/SKILL.md
arc skill install --force          # overwrite a different, existing file
```

The skill text is embedded in the `arc` binary. After editing `skills/arc/SKILL.md`, run `scripts/embed-skill.sh` to regenerate `Sources/ArcAgentKit/SkillText.swift` (a test fails if they drift apart).

## Factory Director

`scripts/factory` watches the Arc project and repository state, waking a persistent Director session when tickets change, `HEAD` moves, or tracked/untracked Git status changes. It also runs a periodic reconciliation cycle every five minutes by default, so externally resolved blockers can be detected even without a recorded change.

```sh
scripts/factory
ARC_FACTORY_RECONCILE_INTERVAL=600 scripts/factory  # reconcile every 10 minutes
```

`ARC_FACTORY_MIN_SLEEP` and `ARC_FACTORY_MAX_SLEEP` control unchanged-project polling backoff. `ARC_FACTORY_RECONCILE_INTERVAL` caps how long the Director can remain asleep between full reconciliation cycles.

Tickets have a `waiting_on` field (currently `user` or nobody), separate from status. Agents set it to `user` when they need an answer, a decision or a review (a ticket moved to `in_review` is marked too), and the app shows a person badge on those tickets in the list and board views. It clears when you comment on the ticket in the app or the ticket is closed, and you can set or clear it from the ticket's Waiting on property or its right-click menu.

The factory only wakes the Director when something is actionable: an in-progress ticket, an `in_review` ticket not yet marked as waiting on you, or an unblocked `todo` ticket, none of them waiting on you. If every open ticket is waiting on you, blocked by another ticket, or in the backlog, changes and the periodic reconcile cycle are skipped and the log says why. Answering a parked ticket makes it actionable again.

At the start of each cycle, the factory prints the ticket identifiers in the active, review, ready, waiting, blocked, and backlog queues. While the cycle runs, it describes the Director's current reads, shell commands, worker status, and agent handoffs instead of only printing raw tool names. If activity goes quiet, a heartbeat says whether the Director is executing a tool, waiting for a named worker, or waiting for its next response; `ARC_FACTORY_PROGRESS_INTERVAL` controls the heartbeat interval (15 seconds by default). Press Enter during a cycle to request an immediate progress update, or type a question to steer the active Director. While sleeping, Enter forces a Director cycle regardless of Arc or Git state, and a typed question wakes the Director to answer it.

Each cycle ends with a `FACTORY_STATUS:` line from the Director saying why it stopped (`picked`, `waiting_on_you`, `blocked`, or `nothing_to_do`), and the factory logs deterministic Arc counts (waiting on you, in progress, in review, todo, blocked) after each cycle and poll. When started inside Rex (`REX_SESSION` and `REX_BLOCK` set), the factory also renames the tab to match, for example `factory · idle · 2 for you · next 14:32`, or `sleeping` while there is actionable work, and restores the original name on exit. If Rex rejects a rename, the title is disabled and the factory carries on.

Set `REX=1` when starting the factory from a Rex pane to show local native subagents in the Director's existing window. The Director remains the focused left pane. Workers are stacked three per column; worker 4 starts the next column, workers 5–6 stack below it, and worker 7 starts a third column. The factory moves pi-subagents' original Rex block rather than replacing it, so status, steering, resume, reconciliation, and exact-block cleanup keep their existing identity. A placement failure fails the launch instead of leaving a worker in another tab.

Bounded manual Rex check:

1. In a disposable Rex session, run `REX=1 scripts/factory` and wait for the sleep prompt.
2. Enter: `Manual layout check: launch seven local scout subagents concurrently; have each sleep for 20 seconds before replying, then wait for all seven.`
3. While they run, use `rex session inspect "$REX_SESSION" --json` from another terminal. Confirm one window contains the focused Director block plus worker columns of 3, 3, and 1.
4. Steer or inspect one worker through pi-subagents, then let all workers finish. Confirm their exact blocks close and the Director pane remains open, unmoved, and focused.

## Importing from Linear

`arc import linear <folder>` reads an export folder (`projects.json`, `teams.json` and `issues-*.json`, as written by the export step described in `openspec`/the project notes) and creates projects, milestones, labels, tickets with their original keys (`FIC-123`), parents, relations, comments with their threads, link attachments and downloaded uploads.

Finish and verify the import on the primary Mac **before enrolling the database in sync**. You can rerun or reset the import while the database is still unenrolled:

```sh
arc import linear import/linear --dry-run   # report only; nothing is written
arc import linear import/linear             # create new, update changed, skip unchanged
arc import linear import/linear --force     # also overwrite tickets you edited in Arc since the last import
arc import linear --reset --yes             # remove everything an import created, then start over
```

A re-run uses local import bookkeeping to leave tickets you edited in Arc alone (and says so). It never removes comments, labels or relations you added yourself and ends with a verification pass that compares the database with the export; the exit status is 1 if anything does not match. Uploads hosted by Linear are saved under `attachments/linear` next to the database.

To sync it, seed from that verified database and join from a freshly prepared peer database on the other Mac; do not import the export again there. Imported keys, relationships, links and downloaded uploads sync with the tracker; export files and importer bookkeeping stay local. Imported file metadata retains its source identity, but signed Linear URL parameters are not sent. Once enrolled, Arc rejects Linear import and reset, including dry runs and while sync is paused or joining. Use ordinary Arc edits and deletes instead.

### Production tracker backup and enrollment

Production sync is **off by default**. Open a supported signed Arc release normally and use the same iCloud account on both Macs. Development, ticket preview, and scratch smoke tests use separate workflows and must not use real tracker data.

1. On the Mac with the data you want to sync, finish and check any Linear import first. In **Arc → Settings → Sync**, choose **Set Up iCloud Sync…** → **Sync this Mac’s Arc data**. If there’s no existing upload, choose **Make Backup**. Arc saves and checks a local recovery copy of the database and attached files; **Show Backup in Finder** lets you find it. Only **Confirm First Upload** allows Arc to start the upload. If the data or attachments changed after the backup, check again and make a fresh backup before confirming.
2. When the first Mac finishes uploading, use **Set Up iCloud Sync…** → **Get my Arc data from iCloud** on the other Mac. Arc checks for finished data in that account and stops rather than guessing between copies or joining an unfinished upload. Choose **Download and Use iCloud Data on Reopen**, then quit and reopen Arc. Your iCloud data downloads into a separate copy. Arc doesn’t replace, combine, or upload the Arc data already on that Mac.
3. **Settings → Sync → Arc Data** shows what’s open now and lets you choose which copy Arc opens next time. Switching copies keeps both on this Mac. If Arc can’t reopen the selected iCloud copy, it tells you and opens this Mac’s original Arc data without creating a replacement iCloud copy.

Arc resumes an already enrolled copy when you reopen it, including an interrupted upload or download. Settings shows the number of acknowledged records during the first upload (not bytes transferred), and a spinner during checks, downloads and regular sync. **Pause Sync** keeps changes and cloud data; **Resume Sync** uses the original iCloud account. Arc retries temporary outages, or you can choose **Retry Sync**. Sign back in to the original account to continue after an account change. For a first upload that was confirmed but not yet enrolled, repeat setup on the same source and account, with a fresh backup and confirmation. Don’t delete cloud data, reset the enrollment, or retry the first upload from a different source.

The app’s copy selection doesn’t affect CLI or MCP. An explicit `ARC_DB_PATH` also takes precedence in the app without changing the saved selection. The CLI never starts the sync worker. If an attachment can’t upload, restore the original file before retrying. Before rollback, preserve work made since the backup and restore to a separate location rather than opening a newer database with an older Arc build.

### Synced files and offline use

Arc saves new files locally before syncing them. You can open them while offline, and staged files survive a restart. File names, sizes and embedded-image references can appear on another Mac before the bytes are available. Opening a file or viewing an embedded image downloads and verifies the bytes when online. A previously downloaded copy may still work offline; if there is no usable copy, Arc shows the name and that it is unavailable. Retry after reconnecting. If the source file is missing before upload, restore it in the original store's `attachments` folder so sync can retry. Arc does not download from the recorded Linear provenance URL.

Managed attachment references use the same ID on both Macs. Arc upgrades legacy Markdown destinations it can safely match to an attachment on that ticket. Unmatched local-file links and images are unavailable in enrolled trackers. Removing an attachment removes its synced record, not its bytes immediately: CloudKit retains unreferenced immutable assets. Shared import files, local cache copies, and files retained to finish an in-progress seed may also remain on disk. The signed two-Mac test verified opening a synced file and rendering a synced Markdown image.

## License

Arc is released under the [MIT License](LICENSE).
