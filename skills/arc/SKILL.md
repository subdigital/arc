---
name: arc
description: Work with the Arc issue tracker. Use when the user mentions Arc tickets (ARC-12 or a local TEMP-1), asks what to work on next, or wants progress, plans or follow-up work recorded in their local Arc projects.
---

# Arc

Arc is a local issue tracker that the user and their coding agents share. The user sees every change you make in the Arc app within a couple of seconds, so treat tickets as the shared record of what is planned, in progress and done.

## How work is organized

- A **project** contains **tickets**.
- Any ticket may have a **parent** ticket, to any depth and even in another project. A ticket with children plays the role of an epic or a task with subtasks; there are no separate kinds.
- With sync off, new tickets are numbered per project prefix (`ARC-n`, `GIFT-n`, …; see `arc project list`). A project's prefix is suggested from its name and can be changed with `arc project update --prefix`; it only affects tickets created afterwards. Moving a ticket to a project with another prefix keeps its key unless the user chooses to renumber it. Permanent Arc numbers are never reused. Imported tickets keep their own key (for example `FIC-123`). In a sync-enrolled database Arc issues a local `TEMP-n` key until promotion to `ARC-n`. The issuing Mac still accepts the alias afterward. References are case-insensitive, and a bare number (`12`) means `ARC-12`. CLI and MCP results always use the current `identifier`, not the alias used in a request.
- Tickets can have **labels** (any name; a label is created the first time it is used), a **milestone** of their project, **links and files** (stored next to the database), and **relations** to other tickets: `blocks` / `blocked_by`, `related`, `duplicate_of` / `duplicated_by`. A ticket with an open blocker is shown as blocked.
- Comments can be replies, imported comments keep their author's name, and agent comments may identify the specific agent that posted them.
- Deleting a ticket keeps its children (they become top-level), and moving a ticket to another project does not move its children.
- Statuses, in workflow order: `backlog`, `todo`, `in_progress`, `in_review`, `done`, `canceled`. `done` and `canceled` are closed; the rest are open.
- Priorities: `urgent`, `high`, `medium`, `low`, `none`.
- **`waiting_on`** says who a ticket is waiting on: `user` (shown to the user as a person badge in the app) or none. It is separate from status: a `todo`, `in_progress` or `in_review` ticket can all be waiting on the user. It clears by itself when the user comments on the ticket or the ticket is closed.

Descriptions and comments are GitHub Flavored Markdown: headings, lists, task lists (`- [ ] step`), tables, fenced code blocks with a language tag, and ticket references like `ARC-12` (rendered as links when the ticket exists). `TEMP-n` text is not a portable link. Use the app’s **Copy Markdown Link** action for a stable link that displays the current reference after promotion.

## Workflow

1. **Find the work.** If the user named a ticket, read it. Otherwise list open tickets in the relevant project.
2. **Read the ticket** completely, including its description, children and earlier comments, before changing anything.
3. **Claim it.** Set the status to `in_progress` before you start.
4. **Leave progress notes** as comments when something worth recording happens: a decision, a finding, a blocker, a partial result. Keep them short and factual, and identify yourself with the MCP `agent` parameter or CLI `--agent` option.
5. **Record follow-up work** as new tickets instead of silently expanding the current one. Give a ticket a `parent` for a step of the current ticket.
6. **Ask when you are stuck on the user.** If you need an answer, a decision or something only the user can do, leave a comment that says exactly what you need, then set `waiting_on` to `user` so the ticket shows up as needing them. Do not set it for ordinary progress notes or for blockers other tickets or tools can clear.
7. **Finish.** Add a closing comment summarizing what changed and how it was verified, then set the status to `in_review` with `waiting_on` set to `user` (or `done` if the user told you to close it yourself). Everything the user needs to review must be reachable from the ticket (see below).
8. **Drop unwanted work** by setting it to `canceled`. Agents cannot delete tickets through MCP.

Do not create projects unless the user asks or no existing project fits. Do not change tickets you were not asked to touch.

## Make review material reachable from the ticket

The user often reviews tickets in the Arc app on a phone, with no access to your checkout. Before you set `waiting_on` to `user`:

- **Attach or link every artifact they must read or look at.** Attach images and other files with `arc attach --file` (or the MCP `add_link`). Link documents and pull requests by URL, for a file on GitHub as a link pinned to the commit (`https://github.com/<owner>/<repo>/blob/<commit>/<path>`). A repository path alone is not enough. If the file is not pushed yet, push it or attach it.
- **Put the decision in the comment.** Lead with your recommendation and what you need from the user, then list open questions so each can be answered in a word or two.
- **Don't ask for a review with nothing to look at.** If the requested output could not be made, say what is missing and why, and leave `waiting_on` unset unless the user has to unblock it.

## Design tickets

A ticket that asks for a design (labelled `design`, or titled or described as one) is answered with mockups first, not a document alone:

1. **Mockups.** Render the proposed screens as images the user can approve or reject: SwiftUI views (or the project's own UI framework) using the app's real components and made-up data, captured on the simulator. They are mockups, not the running app. Use a design tool such as Paper only when the ticket asks for it; if that tool is unavailable, say so and deliver rendered mockups anyway.
2. **Options.** When the request is ambiguous or leaves real choices open, show two or three distinct options named "Option A: ...", "Option B: ...". For a small, clear change, one design is enough.
3. **Doc.** Write the proposal in Markdown under the repository's `design/` folder, push it, and link it from the ticket at its commit.
4. **Attach** each mockup to the ticket with `arc attach --file`, then finish as above.

Don't implement the feature in a design ticket; building it is a separate ticket. If the user asks for a working prototype after approving the mockups, make that its own child ticket.

## Using the MCP tools

If the `arc` MCP server is registered (`claude mcp add arc -- arc mcp`), use its tools:

| Tool | Purpose |
| --- | --- |
| `list_projects` | List projects (names are what other tools take). |
| `create_project` | Create a project. |
| `list_milestones` | List milestones in `project`, with id, name, description and target date. |
| `create_milestone` | Create a milestone; required `project` and `name`, optional `description` and `target` (YYYY-MM-DD). Use its name as a ticket's `milestone` in the same project. |
| `list_tickets` | List tickets; filters: `project`, `status`, `priority`, `parent`, `label`, `milestone`, `query`, `include_closed`, `limit`. |
| `get_ticket` | One ticket with description, parent, children and comments. |
| `create_ticket` | Create a ticket; `title` plus `project` (or `parent`, which supplies the project); optional `labels`, `milestone`. |
| `update_ticket` | Change status, priority, title, description, project, parent (`none` clears it), `labels` (replaces them), `milestone`. |
| `add_comment` | Add a comment; pass optional `agent` to identify the specific agent that wrote it. |
| `add_relation` / `remove_relation` | `ticket`, `relation` (`blocks`, `blocked_by`, `related`, `duplicate_of`, `duplicated_by`), `other`. |
| `add_link` | Attach a URL (a pull request, a design…) to a ticket. |

Examples:

```json
{"tool": "list_milestones", "arguments": {"project": "Website"}}
{"tool": "create_milestone", "arguments": {"project": "Website", "name": "Beta", "target": "2026-12-31"}}
{"tool": "create_ticket", "arguments": {"project": "Website", "title": "Beta testing", "milestone": "Beta"}}
{"tool": "list_tickets", "arguments": {"project": "Website", "status": ["todo", "in_progress"]}}
{"tool": "update_ticket", "arguments": {"ticket": "ARC-12", "status": "in_progress"}}
{"tool": "add_comment", "arguments": {"ticket": "ARC-12", "body": "Parser done. Starting on the tests.", "agent": "Engineer"}}
{"tool": "create_ticket", "arguments": {"title": "Add tests", "parent": "ARC-12"}}
{"tool": "update_ticket", "arguments": {"ticket": "ARC-12", "status": "in_review"}}
```

Tool results are JSON text. A failed call comes back marked as an error with `{"error": {"code": ..., "message": ...}}`; read the message and fix the request (for example, an unknown project lists the existing project names).

## Using the `arc` CLI

When MCP is not available, use the CLI with `--json` so the output is easy to parse:

```sh
arc project list --json
arc list --project Website --json                    # open tickets only
arc list --project Website --status done --json      # closed ones need --status or --all
arc show ARC-12 --json
arc update ARC-12 --status in_progress --json
arc comment ARC-12 --agent Engineer "Parser done. Starting on the tests."
arc create --project Website --title "Fix footer" --priority high --json
arc create --parent ARC-12 --title "Add tests" --json   # child ticket: project comes from the parent
arc update ARC-12 --status in_review --waiting-on user --json   # needs the user; also: arc list --waiting-on user
arc update ARC-12 --waiting-on none --json                      # clear it (a user comment or closing clears it too)
arc create --project Website --title "Fix footer" --label bug --label mobile --json   # labels are created on demand
arc relate ARC-12 blocked_by FIC-9                  # also: blocks, related, duplicate_of; arc unrelate to remove
arc attach ARC-12 --url https://github.com/org/repo/pull/7 --title "PR"
arc milestone list Website
```

Long text can come from stdin with `-`:

```sh
arc comment ARC-12 --agent Engineer - <<'NOTE'
Implemented the parser.

- [x] Headings and lists
- [ ] Tables
NOTE
arc update ARC-12 --description - < description.md
```

Exit status is 0 on success and non-zero on error. With `--json`, errors are printed to stdout as `{"error": {"code": ..., "message": ...}}` where `code` is one of `not_found`, `invalid_argument`, `conflict`, `database_busy` or `schema_too_new`. If the database is busy, wait a moment and retry.
