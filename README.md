# Arc

A lightweight native macOS issue tracker for one person and their coding agents.

- **Projects** contain **tickets**; any ticket can have a **parent** (to any depth), so there are no separate epics, tasks or subtasks.
- Every ticket gets a permanent identifier (`ARC-1`, `ARC-2`, …) from one global counter. Tickets imported from another tracker keep their own key (`FIC-123`).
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

The scripts validate the profile's team, app ID, CloudKit container, environment, expiration, and authorization for this Mac. They generate entitlements and set the bundle's CloudKit container from the same configuration. The signed app uses the configured CloudKit container for zone setup. CloudKit failures do not prevent local use.

### Developer ID release and notarization

1. Install your Developer ID Application certificate and set `ARC_RELEASE_SIGNING_IDENTITY` to its name or fingerprint.
2. Run `mise run signing-prepare`. It validates the local profile cache (default: `.local/signing/ArcDeveloperID.provisionprofile`), or copies a matching installed profile. To allow download via your locally authenticated ASC CLI, also set `ARC_RELEASE_PROFILE_NAME` to the name of your active Developer ID profile. The profile must authorize the configured app and container for Production CloudKit.
3. Run `mise run notary-setup` to store credentials in the login keychain. It uses your configured team ID and prompts for an Apple Account email (unless `ARC_NOTARY_APPLE_ID` is set) and app-specific password. Alternatively, store credentials directly with `xcrun notarytool store-credentials` using a local App Store Connect API key. The keychain profile defaults to `ARC_NOTARY`; override it via `ARC_NOTARY_KEYCHAIN_PROFILE`.
4. Run `mise run release`. It builds with the hardened runtime and Production CloudKit entitlements, signs the helper without CloudKit, then notarizes, staples, and verifies the app.

## Data location

All data lives in one SQLite file: `~/Library/Application Support/Arc/arc.sqlite`. Set `ARC_DB_PATH` to use a different file (both the app and the CLI honor it), which is handy for trying things out:

```sh
export ARC_DB_PATH=/tmp/arc-demo/arc.sqlite
```

## Command-line tool

Install it from the app (Settings → Agents → Install Command Line Tool), or put `.build/debug/arc` / `Arc.app/Contents/Helpers/arc` on your `PATH`.

Tickets are referred to as `ARC-12`, `arc-12` or just `12` (imported tickets keep their own key, e.g. `FIC-123`); projects by name (any case). Statuses are `backlog`, `todo`, `in_progress`, `in_review`, `done`, `canceled` (`"In Progress"` and `in-progress` work too); priorities are `none`, `urgent`, `high`, `medium`, `low`.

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

It is safe to run again:

```sh
arc import linear import/linear --dry-run   # report only; nothing is written
arc import linear import/linear             # create new, update changed, skip unchanged
arc import linear import/linear --force     # also overwrite tickets you edited in Arc since the last import
arc import linear --reset --yes             # remove everything an import created, then start over
```

Every imported item carries an external id and a content fingerprint. A re-run leaves tickets you edited in Arc alone (and says so), never removes comments, labels or relations you added yourself, and ends with a verification pass that compares the database with the export; the exit status is 1 if anything does not match. Uploads hosted by Linear are saved under `attachments/linear` next to the database.

## License

Arc is released under the [MIT License](LICENSE).
