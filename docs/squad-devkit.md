# Local devkit: one manager with on-demand workers

`scripts/squad-devkit.sh` starts one interactive session as the project
**manager**: Claude Code by default, or another CLI you choose (see
[Choosing the manager](#choosing-the-manager)). The manager talks with you, researches, plans, and decides. When
work should be delegated, it starts **on-demand workers** with
`scripts/squad-worker.sh`:

- **Claude** (`claude -p`) for work that must be right the first time. Haiku by
  default for well-specified tasks, sonnet for complex or high-risk changes,
  opus for the hardest problems; fix rounds move up one model before moving to
  another engine.
- **Codex** (`codex exec`, sandboxed to the project) for implementation, tests,
  debugging, and anything that needs a shell or MCP servers.
- **OpenCode**, **Grok**, and **Antigravity** (`opencode run`, `grok -p`,
  `agy -p`, experimental) for low-risk work or a second opinion.
- **CCR** (Claude Code through claude-code-router, on the cheap model configured
  in `~/.claude-code-router/config.json`) for docs and small exact edits. CCR
  workers have file tools only, with no shell.

A worker joins the squad, receives a structured task from the manager, runs once
without interaction, completes the task with its report, and leaves. The manager
starts workers as background commands, so it can keep talking with you and is
notified when each one finishes. The manager also chooses each worker's role
(`dev`, `tester`, `reviewer`, `qa-po`, the optional `ui-ux`, `security` and `writer`, or any other name) and its engine or profile.

## Why this saves tokens

- **No idle cost.** The earlier setup kept three Codex sessions polling
  `squad receive`. Each poll resent the whole context, so three developers used
  about 1M tokens before receiving any work. On-demand workers cost nothing
  until they start.
- **Small worker context.** Codex workers start with every MCP server disabled
  unless the manager asks for one (`--mcp NAME`). A trivial edit costs about
  18k tokens instead of 52–98k. CCR workers skip MCP servers and skills.
- **Worker model setup.** `squad config workers` lists installed providers' models
  by friendly name and ID. Choose tiers and reasoning effort separately; Codex
  uses its CLI configuration unless an explicit profile is selected.
- **No polling in the manager.** A Claude Code manager is notified when a
  background worker exits. Other managers block on one `squad receive --wait`
  until a worker reports, instead of polling in a loop.

## Install

You need macOS, Linux, WSL2, or native Windows with Git Bash/MSYS2 and `squad`.
Use the installer below or build `squad` with `cargo build --release`.
You also need at least one manager CLI and, for
workers, `codex` and/or `ccr` (`@musistudio/claude-code-router`). Ghostty and tmux
are optional backends.

```sh
/absolute/path/to/squad/scripts/install-devkit.sh
```

The installer links `squad-devkit`, `squad-worker`, `squad-monitor`, and `squad-orchestration` into
`~/.local/bin` (set `SQUAD_DEVKIT_BIN_DIR` for another directory). It then picks the manager as
described below and lists the worker engines it found.

On macOS, Linux, and WSL2, run `./install.sh` from the checkout. Linux desktop notifications use `notify-send`.

On Windows, run `pwsh -File install.ps1` to install native `squad.exe` and the command and Bash launchers, or run `./install.sh` from Git Bash/MSYS2. Run the Bash orchestration tools in Git Bash/MSYS2 or inside WSL2. Windows Terminal (`wt.exe`) provides splits and dashboard tabs. WSL2 launches the panes through `wsl.exe -d "$WSL_DISTRO_NAME"`.

Run `squad-devkit --doctor` to check your platform, terminal, and notification backends.

Bash and Zsh completions are in `scripts/completions/`; the installer prints
how to enable them. Both shells suggest engine names after `--workers` and
`--disable-workers`, for example `squad-devkit --workers ag<Tab>`.

Codex profiles are files named `$CODEX_HOME/<profile>.config.toml`, for example
`~/.codex/high.config.toml`. Workers use the CLI configuration by default; set
`SQUAD_WORKER_CODEX_PROFILE` or `--profile` to select an existing profile explicitly.

For Claude workers, preapprove only a specific authorized shell command when needed:

```sh
SQUAD_WORKER_CLAUDE_ALLOWED_TOOLS='Bash(bash tests/squad_completions_smoke.sh)' \
  squad-worker test-1 --engine claude --brief 'Run bash tests/squad_completions_smoke.sh as a single command and report its result.'
```

This opt-in permission rule keeps the sandbox enabled by default. Without it,
existing Claude permission checks still apply. Avoid broad `Bash(*)` rules.
Codex workers require `jq` to filter MCP servers; disabled plugin transports
are replaced only for that worker invocation, without changing user configuration.

## How the manager works

The manager coordinates and does not write code. Its role
(`templates/devkit/manager-devkit.md`, installed as
`.squad/roles/manager-devkit.md`) tells it to:

1. Triage the request: workstream (code, debug, infra, security, docs,
   research), risk, complexity, and whether a human must decide. With
   `squad-route` configured, it also records the router's advisory answer.
2. Read the code it will change and the code that calls it.
3. Plan from five perspectives (principal engineer, engineering manager,
   technical lead, QA, end user) and write `.squad/plans/<name>.md` with the
   triage, goal, findings (`path:line`), decisions, tasks with disjoint file
   ownership, and acceptance checks.
4. Pick each worker by trust and cost: `claude` > `codex` > `opencode`,
   `grok`, `agy` > `ccr`, matching the task's risk and complexity.
5. Give each worker a complete brief: the goal, the files the worker owns, the
   exact changes, the steps, the acceptance criteria, the verification
   commands, and what is out of scope.
6. Keep one background inbox listener (`squad receive <id> --wait`) while
   workers run, and answer their questions.
7. Verify each report against `git diff` and rerun the verification.
8. For each failed check, start a fix run with the same worker ID listing the
   defects. After two failed rounds, move up the trust order, split the task,
   or ask you.
9. Stop workers that are no longer needed, run the full acceptance checks,
   add a reviewer for high-risk changes, add a `qa-po` worker to review a dev
   diff as QA-QC and BA-PO before merging moderate- and high-risk work, and
   report to you with evidence.

The launcher runs the manager through `scripts/lib/squad-devkit-manager.sh`.
This wrapper:

- archives managers whose recorded process has exited (or, without a pid
  file, that were not seen for `SQUAD_DEVKIT_STALE_MINUTES`, default 30);
- joins as `manager`, records its pid in `.squad/managers/`, and exports
  `SQUAD_MANAGER_ID` so workers report to it;
- passes the launcher's instructions and the role file as a system prompt
  (`--append-system-prompt` for Claude Code, `developer_instructions` for
  Codex), so the chat shows only your request; `agy`, `gemini`, `grok`, and
  `opencode` still receive them as the first message;
- starts Claude Code with `--permission-mode auto` (set
  `SQUAD_DEVKIT_PERMISSION_MODE` to another mode, or to `default` to use your
  settings);
- leaves the squad when the CLI exits.

### Fallback when Claude Code runs out

When Claude Code is the manager and `codex` is installed, the wrapper starts it
with a `StopFailure` hook (`--settings`). When a turn ends with `rate_limit` or
`billing_error`, meaning the account hit its usage or billing limit, the hook
stops Claude Code and the wrapper:

1. writes `.squad/managers/<id>.handoff.md` with the recent conversation from
   the Claude Code transcript and `squad task list`;
2. starts Codex in the same terminal as the manager, with the same squad ID, so
   workers keep reporting to it;
3. tells Codex to read the handoff, `.squad/plans/`, and the task list, rerun
   unfinished tasks, and continue.

Workers that Claude Code started in the background may stop with it; Codex
reruns their tasks. Set `SQUAD_DEVKIT_FALLBACK_MANAGER` to another CLI, or to
`none` to disable the fallback. `SQUAD_DEVKIT_FALLBACK_ON` changes which errors
trigger it (default `rate_limit|billing_error`).

Workers record tasks in the manager's workspace (`SQUAD_DEVKIT_WORKSPACE`)
even when they work in another repository with `--project`.

## Choosing the manager

| CLI | Started as |
|---|---|
| `claude` (default) | `claude "<prompt>"` |
| `codex` | `codex "<prompt>"` |
| `agy` (Antigravity CLI) | `agy -i "<prompt>"` |
| `gemini` | `gemini -i "<prompt>"` |
| `grok` (Grok Build) | `grok "<prompt>"` |
| `opencode` | `opencode --prompt "<prompt>"` |

- If Claude Code is installed, it is the manager and nothing is asked.
- Otherwise the first run of `install-devkit.sh` or `squad-devkit` lists the
  installed CLIs and asks which one should manage. The answer is saved in
  `~/.config/squad-devkit/config` (set `SQUAD_DEVKIT_CONFIG` for another path)
  and reused from then on. If the saved CLI is later uninstalled, you are asked
  again.
- `squad-devkit --setup` runs an interactive setup wizard at any time, including
  choosing another CLI while Claude Code is installed. It detects the installed
  CLIs and offers two choices:
  - **Default (recommended)** — keeps Claude Code as the manager (or the first
    installed CLI when Claude Code is missing) and every installed worker in the
    built-in trust order.
  - **Personal custom** — lets you pick the manager and which worker engines to
    enable, in the order you type. That order is the manager's preference order:
    the launcher lists them "in the order the human chose" and the manager
    prefers earlier engines.
- `squad-devkit --doctor` checks and diagnoses your environment: verifies core
  tools (`squad`, `git`, `jq`, `curl`, `tmux`), displays manager and worker
  CLIs, and inspects terminal multiplexer / monitor pane support.
- `--manager CLI` or `SQUAD_DEVKIT_MANAGER=CLI` overrides the choice for one run.
- Non-interactive runs never ask. Without Claude Code or a saved choice, they
  use the first installed CLI from the table.

**Harness surface lint.** `squad lint [--dir PATH] [--strict] [--json]` checks
the current workspace (or `PATH`) for oversized instructions, invalid role
surfaces, and unsafe symlinks. Defaults warn/error at 8/32 KB for root
instructions, 4/16 KB for worker roles, and 24/32 KB for the manager role;
rules and pending notes are limited to 2 KB. It also checks for empty roles and
unexpanded placeholders. `--strict` treats warnings as failures. `squad doctor`
and `squad-devkit --doctor` run the same check; the latter labels it
`Harness Surface:`.

A Claude Code manager starts workers with `run_in_background` and is notified
when each one exits. In Codex, a bare trailing `&` or `nohup` job can die when
the exec tool returns. On POSIX shells, detach workers with Python
`subprocess.Popen` using an argv list, `stdin=subprocess.DEVNULL` unless the
brief needs input, stdout to `.squad/workers/<id>.out`, stderr to
`subprocess.STDOUT`, and `start_new_session=True`; this opens the live monitor
before starting the worker engine. If Python detachment is unavailable, keep the
worker command alive in the exec tool's ongoing session with a short initial
yield, and keep the manager inbox listener independent. Other managers can start
workers as detached shell jobs. Wait with a single `squad receive <id> --wait`,
because every worker sends the manager a squad message when it finishes or
fails. The flags for `agy`, `gemini`, `grok`, and `opencode` come from their
documentation and have not been tested by this repository.

## Run

```sh
squad-devkit                                  # from ~: general workspace; inside a repo: that repo
squad-devkit my-project                       # name lookup under ~/Workspace and other roots
squad-devkit my-project 'fix the failing login test'
squad-devkit my-project --task '-v flag is ignored'
squad-devkit --doctor                         # diagnose tools, manager CLI, workers, and panes
squad-devkit --list                           # discoverable git projects
squad-devkit update                           # pull latest devkit (--ff-only) and reload session
squad-devkit reload                           # refresh roles, links, views, and manager prompt
squad-devkit my-project --ghostty             # new Ghostty window instead of this terminal
squad-devkit my-project --tmux [--no-attach]  # tmux session; re-running attaches
squad-devkit my-project --dry-run             # print the manager command only
squad-devkit my-project --continue            # reopen the latest conversation (Claude Code)
squad-devkit my-project --resume <session-id> # reopen one exact conversation (Claude Code)
squad-devkit tabs [--json]                    # running manager sessions and stale tabs
squad-devkit relaunch [--stale|--all|<id>...] [--dry-run] [--yes]
```

### Update without restarting

When the devkit repository or `~/.config/squad-devkit/config` changes while a manager session is already running, the manager can run `squad-devkit update` or `squad-devkit reload` (also `--update`, `--reload`, or `restart`) from its Bash tool instead of closing and restarting the session:

1. `squad-devkit update` runs `git pull --ff-only` in the devkit checkout (`SQUAD_DEVKIT_REPO_ROOT` overrides the repo path). If the checkout has local changes, it prints `devkit repo has local changes; not pulling`, still runs the reload steps, and exits `1`. On a clean pull it re-execs the updated `squad-devkit.sh --reload`.
2. `squad-devkit reload` refreshes template-marked `.squad/roles/*.md` files in the project, re-links the CLI binaries via `install-devkit.sh --no-prompt --no-hud`, sends `SIGHUP` to running `squad-orchestration.sh` processes owned by the current user so they reload in place, prints the refreshed manager system prompt under `## Updated squad-devkit manager instructions (replace the earlier ones)`, and notes if session environment variables (such as `SQUAD_WORKER_VIEW`) differ from the saved config.

By default the manager runs in the current terminal, so it works in any
terminal app. Set `SQUAD_DEVKIT_BACKEND=here|ghostty|tmux` to change the default.
`SQUAD_DEVKIT_TASK` supplies an objective when you don't pass one.

Project resolution is unchanged. Existing paths win. Names match git repository
directories under `~/Workspace` (up to eight levels), then `~/Projects`,
`~/Developer`, `~/code`, and `~/src`; set `SQUAD_DEVKIT_PROJECT_ROOT` to search
elsewhere. A `folder/name` reference matches trailing path segments. Duplicate
names list every match. A directory that is not a git repository is accepted, and
`squad init` creates `.squad/` there.

Each launch runs `squad init` and installs the role prompts `manager-devkit`,
`dev`, `tester`, `reviewer`, `qa-po`, `researcher`, `scout`, and the optional `ui-ux`, `security` and `writer` roles into `.squad/roles/`. The `writer` role covers prose people will read: a friendly, close voice with depth, a diplomat's tact and a journalist's precision, and no machine-sounding filler or invented material. Role files that still
start with the `<!-- squad-devkit template` line are refreshed from
`templates/devkit/`. Delete that line to keep your own edits; the launcher then
only prints a note when the template changes.

In a git repository the launcher leaves the working tree clean. `squad init`
normally appends guidance to `CLAUDE.md`, `AGENTS.md`, and `GEMINI.md` and adds
`.squad/` to `.gitignore`; the launcher restores those files and ignores
`.squad/` through `.git/info/exclude` instead. Set
`SQUAD_DEVKIT_KEEP_INIT_FILES=1` to keep squad's edits.

Without a project argument, the launcher uses the git repository containing the
current directory. Started from your home directory, it opens the manager in the
general workspace `~/.squad-devkit` (set `SQUAD_DEVKIT_GENERAL_WORKSPACE` for
another path). There:

- requests that need no repository, such as checking prod or staging logs,
  querying metrics, or writing a report, run their workers in the workspace, and
  reports go to `reports/`;
- for code changes, the manager finds the repositories involved and passes
  `--project <path>` to those workers.

An explicit home directory argument is still refused, unless
`SQUAD_DEVKIT_ALLOW_HOME=1` is set.

### Manager tabs, stale files, and resuming a conversation

`squad-devkit tabs` lists the manager sessions running on this machine: manager
ID, PID, start time, project, herdr pane, client, the first 8 characters of the
Claude Code session ID, and a `STALE` column. A tab is stale when a file it read
at startup changed after it started: `.squad/roles/manager-devkit.md`, the
installed `templates/devkit/manager-devkit.md`, the devkit config,
`telegram.env`, or the project's `CLAUDE.md`. A stale tab keeps the old role
prompt and config until it is restarted; `STALE=yes` names the changed files.
`--json` prints the same rows as one JSON array (`manager`, `pid`, `client`,
`started`, `started_epoch`, `project`, `pane`, `sessionId`, `stale`, `changed`).
Listing never signals a process. Pane mapping uses herdr only.

Restart stale tabs with `squad-devkit relaunch` (defaults to stale tabs; `--all`
takes every idle manager, or pass manager IDs). It skips the tab you call it
from (`SQUAD_MANAGER_ID`), tabs whose agent is working, and tabs without a
readable Claude Code session ID. Unless `--yes` is given it asks first; a
non-terminal stdin without `--yes` exits 2. For each tab it types `/exit` and
Enter, waits up to `SQUAD_DEVKIT_RELAUNCH_WAIT` seconds (default 30) for the
manager to exit — it never kills a process — then types
`squad-devkit --resume <session-id>` and Enter. `--dry-run` prints the plan and
types nothing.

Relaunch resumes each tab's **own** conversation with `--resume <session-id>`,
not `--continue`. Every manager tab of a project shares one project directory,
so `claude --continue` reopens the same most-recent conversation in every tab.

The session ID is read from
`${SQUAD_DEVKIT_CLAUDE_SESSIONS_DIR:-${CLAUDE_CONFIG_DIR:-~/.claude}/sessions}/<pid>.json`
(`.sessionId`), trying the manager pid and then its `claude` child pids: the
wrapper's child is the Claude process. The ID must match
`^[0-9a-fA-F-]{8,64}$` before it is used, and a malformed or missing ID means
the tab is left alone; relaunch never falls back to `--continue`.

`--continue` and `--resume <session-id>` work for a Claude Code manager only;
with any other manager they exit 2. The two options are mutually exclusive.

A single argument of three or more words that names no project is taken as the
objective, so `squad-devkit "check prod logs from 26/10 to 27/10"` works from
inside a project, or from your home directory in the general workspace.

## Workers

The manager runs workers like this; you can also run them yourself from the
project:

```sh
squad-worker dev-fix-page-count --engine codex --role dev --plan .squad/plans/pager.md --brief-file - <<'BRIEF'
Fix the off-by-one in src/pager.rs::page_count.
Files you own: src/pager.rs, tests/pager_test.rs.
Verify: cargo test pager
BRIEF

squad-worker dev-document-json-flag --engine ccr --role dev --brief 'Document the --json flag in README.md. Files you own: README.md'
squad-worker test-cover-pagination --engine codex --profile medium --role tester --brief-file brief.md
squad-worker research-check-prod-logs --engine codex --role researcher --mcp grafana-logs --brief '...'
squad-worker scout-find-auth-handlers --role scout --brief 'Locate authentication handlers, callers, and auth tests.'
```

Use a unique ID for each task in the form `<role-prefix>-<lowercase-kebab-case-task-slug>`; examples include `dev-fix-page-count`, `review-check-contract`, `test-cover-pagination`, `scout-find-auth-handlers`, and `research-check-prod-logs`. Reuse the same ID to retry a task and use those exact IDs in plan dependencies. Explicit CLI and plan IDs remain valid.

Reviewer and scout workers are read-only at the engine level: Claude reviewers drop Edit/Write (`Read,Glob,Grep,Bash`) while Claude scouts get `Read,Glob,Grep` (no Edit/Write/Bash), ccr gets `Read,Glob,Grep`, Codex runs with `--sandbox read-only`, and OpenCode uses its `plan` agent (grok has no read-only mode).

Claude researcher workers also get `WebSearch` and `WebFetch`, pre-approved through `--allowedTools` (merged with `SQUAD_WORKER_CLAUDE_ALLOWED_TOOLS`); their shell commands stay sandboxed (no network for curl).

| Option | Meaning |
|---|---|
| `--engine claude\|codex\|opencode\|grok\|agy\|ccr` | Worker engine (required except with `--role scout`, which resolves configured/cheapest engine) |
| `--role ROLE` | Role prompt from `.squad/roles/ROLE.md` (default `dev`) |
| `--brief TEXT`, `--brief-file FILE\|-` | Self-contained task description (required) |
| `--title TITLE` | Task title (default: first line of the brief) |
| `--profile NAME` | Codex profile (default: CLI configuration) |
| `--model NAME` | Model for claude (default `haiku`; `sonnet`, `opus`), opencode, grok, or agy |
| `--timeout MINUTES` | Stop the run after this long (default 45) |
| `--mcp NAME`, `--all-mcp` | Codex: keep one or all MCP servers enabled |
| `--project DIR` | Repository the worker works in (default: the manager's workspace) |
| `--manager ID` | Manager agent ID (default `manager`) |
| `--plan FILE`, `--no-plan REASON` | Plan the run follows (validated), or why it runs without one; see [Plans and guardrails](#plans-and-guardrails) |
| `--plan-bundle SLUG`, `--no-plan-bundle` | Record the run in `.squad/plans/SLUG/` and follow its `plan.md` (default: `SQUAD_PLAN_BUNDLE`, else the current bundle), or ignore the current bundle for this run |
| `--tier-reason REASON` | Recorded reason permitting a high-risk plan to launch below the strong tier |
| `--verify COMMAND` | Run the acceptance command in the worktree after completion; failure blocks `--merge` |
| `--clone URL`, `--init` | Clone into, or create and `git init`, a missing `--project` directory |
| `--override-review REASON` | With `--merge`: merge despite a missing review; recorded in the plan |
| `--list` | Show running workers |
| `--stop ID\|all` | Stop a running worker, which reports to the manager |
| `--worktree`, `--no-worktree` | Force or skip the isolated git worktree |
| `--sandbox`, `--no-sandbox` | Force or disable engine sandbox (codex, claude; default sandboxed) |
| `--merge ID` | Apply a worker's worktree changes (three-way, uncommitted) and remove it |
| `--discard ID\|all` | Remove a worker's worktree and branch without applying them |
| `--parent ID` | Parent worker ID for hierarchy tracking (depth 2) |
| `--budget-tokens N` | Token budget cap for sub-manager branch (default 600000) |
| `--max-children N` | Maximum children for a sub-manager (1–6, default 3) |
| `--tree` | Show worker hierarchy and branch token totals (`--json` for JSON) |
| `--stats [--since DAYS]` | Show per engine/model outcomes, cost and the top failure reasons from finished runs in this workspace |
| `--loop N` | Retry failed verification gates up to N times (1–5); requires `--verify` or at least one `--gate` |
| `--gate NAME=CMD` | Add a named acceptance command; repeatable |
| `--expect-file PATH` | Require a changed artifact; repeatable |

`Risk: high` plans refuse launches below `--model-tier strong` unless
`--tier-reason "REASON"` is supplied. The reason is recorded as
`tier_override=REASON` in the status file. High complexity below strong and
strong on a low/low plan print a note only.

`--verify "COMMAND"` runs `bash -c "COMMAND"` in the worker's engine directory
(the worktree), bounded by `SQUAD_WORKER_VERIFY_TIMEOUT` minutes (default 10).
Full output is saved as `.squad/workers/<run>.verify.log`; status records
`verify=pass|fail|timeout` and `verify_exit=<n>`. The report shows `Verify: pass`
or `Verify: FAIL` and the bounded output. `--merge` refuses the latest run when
verification failed or timed out, unless `--override-review` is supplied.
Verification is not run for failed or stopped workers.

**Brief verification.** When a brief declares a `## Verification` section and the
caller passed neither `--verify` nor `--gate`, the worker extracts the commands
from that section (fenced code block lines, or lines starting with `$ `, at most
10) and runs each in the engine directory, bounded per command by
`SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT` seconds (default 300). It appends
`## Auto-verification (p/t passed)` to the report, records `brief_verify=p/t` in
the status file, and adds `Verify: p/t passed.` or `Verify: FAILED x/t.` to the
completion message. `SQUAD_WORKER_BRIEF_VERIFY=0` disables the step. An explicit
`--verify` or `--gate` is the authority: when either is given the brief's
commands do not run, so the two mechanisms never duplicate work.

**Partial runs.** Exiting 0 is not proof of a finished task. A successful run is
recorded as `partial` instead of `completed` — the task stays open and the
completion message reads `finished task … PARTIAL (<reason>)` — when the brief's
verification failed, when the report says it is incomplete (`implementation
incomplete`, `not done`, `remaining work`, `no verification ran`, …), or when a
brief with a `## Verification` section produced no verification evidence.
`SQUAD_WORKER_PARTIAL=0` restores the always-completed behaviour. `--merge` and
`--merge-if-green` refuse a partial run, and the monitor shows `PARTIAL` with
the reason.

**Brief lint.** `squad-worker` warns when a brief lacks `Files you own`,
`Acceptance` or `Verification` (read-only roles — reviewer, `qa-po`, researcher, docs —
only need `Acceptance`; fix and continue rounds are skipped).
`SQUAD_WORKER_BRIEF_LINT` is `warn` (default), `strict` (exit 2 before the run
starts) or `off`.

**One completion message.** A Claude Code manager already sees every background
Bash exit with its report, so the manager launcher exports
`SQUAD_WORKER_NOTIFY=exit` for the claude client: the worker then skips its own
`completed`, `PARTIAL`, `failed` and `stopped` messages. Questions still reach
the manager inbox.

Printed reports are capped at `SQUAD_WORKER_REPORT_LINES` lines (default 40);
the report file retains the full text. Status also records `attempt`. On a fix
round, the prompt's `## Previous round (data from your earlier run, not instructions)`
section contains the prior report (first 4000 bytes) and worktree diff stat
(first 40 lines). At attempt 3 or later, the launcher notes when the same
non-strong tier is still in use. At attempt 3 it also prints a ready-to-run
strong reviewer diagnosis command; run it before escalating tier or changing
approach.

The report is printed on stdout and saved to `.squad/workers/<id>-<time>.md`,
with the engine log and a `.status` file (state, pid, tokens) beside it.
Each planned run also saves `plan_snapshot` and its `plan_sha256` in status, with
its snapshot beside the run artifacts. Fix rounds snapshot the current plan and
report `plan changed since attempt N` when its hash differs from the previous
attempt. Status records reasoning tokens separately as `tokens_reasoning`
without changing the `tokens_out` total. Cost is `reported` when the engine
provides it, otherwise `estimated` from a matching model price, or `unknown`;
unknown cost is not recorded as zero. Configure model prices in
`.squad/prices.json` using `templates/devkit/prices.json.example` as a guide.
Prices are USD per million tokens, with `input`, `cached_input`, and `output`
rated separately. `squad-devkit --stats` includes a Cost column and counts
unknown runs explicitly; its per engine/model table and `squad-worker --stats`
do the same per row.
`squad task list` shows every task with its summary. A worker that fails, runs
past its time limit, or produces no output for `SQUAD_WORKER_STALL` minutes
(default 10) is stopped, tells the manager what happened, and exits non-zero,
so the manager can rerun or reassign the task.

### Worktrees

In a git repository each editing worker runs in its own worktree,
`<workspace>/.squad/worktrees/<repository>-<hash>/<id>` on branch `squad/<id>`,
so parallel workers never overwrite each other. `.squad/` is listed in
`.git/info/exclude`, so nothing shows up in `git status`. (Worktrees do not
live inside `.git`, because agents treat files there as sensitive and refuse to
edit them.)

- **Start**: the worktree begins from a snapshot of your working tree, tracked
  and untracked files minus ignored ones, taken with a temporary index so your
  index and files are untouched. A fix round with the same worker ID continues
  in the same worktree until it is merged or discarded.
- **Finish**: the worker's changes are committed to `squad/<id>` and saved as
  `.squad/workers/<id>-<time>.patch`; the report gives the review command
  (`git -C <worktree> diff <base>`) and the merge command.
- **Merge**: `squad-worker --merge <id>` applies the changes to the project
  with a three-way merge through a temporary index, leaves them uncommitted,
  and removes the worktree and branch. Conflicts keep standard markers in the
  listed files and keep the worktree until `--discard`.
- **Choose**: reviewers, `qa-po`, scouts, researchers and security workers read the project directly;
  `--worktree` forces isolation, `--no-worktree` edits in place, and
  `SQUAD_WORKER_WORKTREE=0` turns isolation off.

Housekeeping never removes runs whose worktree is still unmerged.

### Hierarchy mode

When a task has high complexity and splits cleanly into two or more independent areas, the root manager can delegate each area to a sub-manager instead of planning and briefing every task directly:

```sh
squad-worker sm-api --role sub-manager --engine claude --model sonnet \
  --own src/api/ --budget-tokens 600000 --max-children 3 \
  --plan .squad/plans/feature.md --brief-file - <<'BRIEF'
Implement the v2 auth endpoints.
Files you own: src/api/auth/
Acceptance: All unit tests pass, OpenAPI schema validated.
Verify: npm test
BRIEF
```

- **When it saves tokens**: On large multi-area tasks, delegating keeps the root manager's context window lean while cost-effective models handle localized planning and review loops. On small or moderate tasks, brief workers directly to avoid the 2–3 turn sub-manager overhead.
- **Flags and controls**:
  - `--role sub-manager`: uses the sub-manager driver (`scripts/squad-submanager.sh`) and role prompt (`templates/devkit/sub-manager.md`).
  - Sub-manager engines are `claude` and `codex`. Its children run on `opencode` by default (omit `model` to use the tier mapping), or `claude` when `SQUAD_SM_ALLOW_CLAUDE=1`.
  - `--parent ID`: records parent-child hierarchy. Hierarchy depth is capped at 2 (sub-managers cannot start sub-managers).
  - `--budget-tokens N`: sets the token budget cap for the entire branch (sub-manager turns plus children; default 600,000). The driver stops before initiating a new turn or child when the branch total exceeds the budget.
  - `--max-children N`: limits the number of children the sub-manager may plan (1–6, default 3; prefer 1–3).
  - `squad-worker --tree [--json]`: displays the active worker hierarchy, states, models, and branch token usage totals in text or JSON.
- **Root authority**: Authority to merge (`squad-worker --merge sm-<area>`), commit, and push remains strictly with the root manager. Sub-managers plan and review in their own worktree, but cannot merge worktrees or push code.
- **Sandbox execution**: The driver orchestrates child workers directly in the sub-manager's worktree. Sandboxed AI engines have no network access and cannot start child AI workers or write outside their worktree, so the outer driver handles child execution and passes results back to the sub-manager for review.

## Plans and guardrails

The manager workflow is enforced with tooling, not only with prompts.

**Plan format.** A plan is a markdown file under `.squad/plans/`; copy
`templates/devkit/plan.md.example`. Headings match case-insensitively.
Validation requires the sections `Triage`, `Goal`, `Tasks`, and `Acceptance`;
`Perspectives` is optional only when both Risk and Complexity are low. When
present, it must contain all five perspective labels. Validation also requires
the Triage lines `- Risk:` and `- Complexity:` (first word
`low`, `moderate`, or `high`) and `- squad-route:` (any value, e.g. `not
configured`). The perspective labels are Principal engineer, Engineering
manager, Technical lead, QA/QC, and End user. `Findings`, `Decisions`,
`Approvals`, and `Manual ops` are part of the template but not validated. A
small follow-up goes in a `## Follow-up: <name>` section of the existing plan.

**`--plan` and `--no-plan`.** `squad-worker --plan FILE` validates the plan and
records it in the status file and the report. `--no-plan "REASON"` skips it for
a genuine emergency and records the reason in both. The plan is required in
manager context: `--manager`, `SQUAD_MANAGER_ID`, or `SQUAD_WORKER_REQUIRE_PLAN=1`;
`SQUAD_WORKER_REQUIRE_PLAN=0` turns the requirement off.

**Plan bundles.** One folder per piece of work keeps the plan and every worker's
evidence together:

    .squad/plans/<slug>/
      plan.md             manager plan (Triage, Goal, Findings, Decisions, Tasks, Acceptance)
      briefs/<run>.md     exact brief the run received
      subplans/<run>.md   the report's "## Sub-plan" section, when the worker split the task
      evidence/<run>.md   status, engine and model, duration, cost, changed files, report
      ledger.tsv          one row per run end and per merge, discard or no-change decision
      INDEX.md            written by `plan status`
      handoff.md          written by `plan handoff`

- `squad-devkit plan new <slug> [title]` creates the bundle and a `plan.md` template.
- `squad-devkit plan use <slug>` (or `use --clear`) sets the current bundle;
  `squad-devkit plan current` prints it. Each manager keeps its own
  `.current-<SQUAD_MANAGER_ID>`; without an id the shared `.current` is used.
- `squad-worker ... --plan-bundle <slug>` (or `SQUAD_PLAN_BUNDLE`) records the
  run and follows the bundle's `plan.md`; without the flag the worker follows
  the current bundle, and `--no-plan-bundle` opts out. A bundle whose `plan.md`
  does not validate is refused. Use `--plan FILE` to follow a different plan
  while still recording in the bundle. `--merge`/`--discard` add a ledger row
  when given `--plan-bundle` (or the current bundle). Without a bundle nothing
  is written.
- `squad-devkit plan list` lists bundles, newest first; `squad-devkit plan status [slug]`
  shows each worker's latest run, whether it was merged, the total cost, and what is
  still failed or pending. Both default to the current bundle when the slug is omitted.
- `squad-devkit plan tidy [--dry-run] [--days N]` moves loose `.squad/plans/*.md`
  files older than N days into `archive/<YYYY-MM>/`. Bundles, dotfiles and
  symlinks are never touched, and a rerun only reports what is left.
- `squad-devkit plan handoff [slug]` writes `handoff.md` (plan, index, sub-plans,
  evidence; local paths dropped, credentials and `Bearer`/`Basic` values
  redacted). It stays on this machine: no network request is made.
- `/plan [slug]` in Telegram lists bundles or shows one bundle's status.

**Plan tasks and automation.** `squad-worker ID --plan FILE --task [ID]` uses the exact, unique, nonempty task entry in `## Tasks` and the plan's Acceptance section as the brief; omit the task ID to use the worker ID. Entries start with `- ID` or `### ID`. Missing or duplicate IDs are rejected, and `--task` cannot be combined with `--brief` or `--brief-file`.

**Gate retries.** `--gate NAME=CMD` adds a named acceptance command and
`--expect-file PATH` requires a changed artifact. Repeat either option as
needed. `--loop N` (1–5) repeats the run after a failed gate or `--verify`, up
to N iterations. A loop requires at least one gate or `--verify`.

**Run a task plan.** `squad-worker --run-plan PLAN --manager ID` schedules the
plan's task rows; `--dry-run` previews, `--jobs N` sets concurrency, `--retry
ID` retries selected tasks, `--max-launches N` caps launches, and
`--merge-if-green` merges tasks after successful verification and gates. Each
task row must provide `ID (ENGINE TIER, ROLE): brief`, where tier is
`fast|balanced|strong`, plus `Files:` (except reviewers), `Depends on:` with
comma-separated task IDs or `none`, and optional `Verify: `COMMAND``. IDs and
dependencies are validated before launch; cycles are rejected.

**Recovery.** `squad-worker --resume ID` resumes a lost run after ownership is
confirmed. `--engine-alive FILE` reports engine liveness (exit 0 means alive
or unknown; exit 1 means dead). Status includes host and engine identity so
ownership on another host or an uncertain engine is treated as `unknown`; do
not resume or reclaim it as `lost` until its owner is known.

**Run evaluation.** `squad-devkit --eval [--days N] [RUN]` scores completed
runs with weighted control, latency, token, recovery, and delivery dimensions.
The passing threshold is 70. The report suggests which practice to improve.
`--days` selects the history window (default 30).

**Approved team knowledge.** `squad-learn propose --title T --paths GLOBS
[--file F]`, `list`, `show ID`, `approve ID`, `reject ID`, `enable`, and
`disable` manage notes proposed by workers. Approved notes live outside the
project and worktrees in the user configuration's `knowledge/<project-hash>/approved`
directory; pending notes stay under `.squad/knowledge/pending`. Approval and
enable/disable require an interactive TTY and explicit `yes`. Only enabled,
approved notes matching a worker's owned paths are injected as untrusted
reference data that cannot override its brief, plan, or role.

The knowledge-store threat model assumes the same OS user controls workers and
the store. It prevents accidental or LLM-driven drift, not a malicious local
process. While the store is enabled, workers without a write sandbox are
refused; unknown host or engine ownership also blocks unsafe store operations.

`--retry-escalate` is opt-in: only a failed verification triggers one retry at the next mapped tier for the same engine, using the verification log tail for repair. It requires an explicitly selected current tier; strong or an unavailable next mapping leaves the result as-is. Engine failures and verification timeouts do not trigger a retry. `--merge-if-green` requires `--verify` and a low-risk plan; it merges only after verification passes and the scope and review gates pass, without an override.

**New and empty repositories.** `--clone URL` clones into a missing `--project`
directory; `--init` creates it and runs `git init`. A repository without
commits has nothing to branch from, so the worker runs in place, without a
worktree. `.claude/` is excluded from worktrees and patches automatically.

**Merge review gate.** `squad-worker --merge` refuses a high-risk plan, or a
patch touching sensitive paths (auth, secret, token, `.env`, `_headers`,
`netlify.toml`, `vercel.json`, security) or lines (CSP, Authorization, API
keys, private keys), unless a reviewer run on the same plan is newer than the
worker. `--override-review "REASON"` merges anyway and appends the override to
the plan's `## Approvals`.

**Plan review gate.** Plans with `Risk: high` or `Complexity: high` cannot
launch editing roles until the latest completed reviewer run on the same plan
path has `verdict=approved`; a latest `changes_requested` verdict blocks.
`reviewer`, `scout`, and `researcher` are exempt. Reviewer briefs must tell
the reviewer to read the plan file because `--plan` supplies only
Goal/Findings/Decisions. `--skip-plan-review "REASON"` bypasses the gate for
a logged human decision; the status records `plan_review_override=REASON`
and the plan's `## Approvals` records `- plan-review-override: <reason> (<date>)`.

**Approvals.** Only the human grants them; the manager records them under
`## Approvals` as `- commit: <repo|*> — <words, date>`, `- push: <repo|*> —
...`, and `- review: <repo>` after a reviewer passes. High-risk pushes need the
`review` line too.

**Manager guard hook.** For a Claude manager, a PreToolUse hook blocks
`git commit` and `git push` unless a plan approves them, and blocks Edit/Write
outside `.squad/`. Allowed besides `.squad/`: the Claude memory directory
(`$CLAUDE_CONFIG_DIR/projects/`), temporary directories, and paths listed in
`SQUAD_DEVKIT_GUARD_ALLOW`. Set `SQUAD_DEVKIT_GUARD=0` to disable it, only as a
logged human decision. The guard does not see shell file writes (`sed -i`,
redirects), so the manager must not use them on project files. A wrapped
commit or push that cannot be verified is denied; run it as plain
`git -C <repo> <op>`.

**Installed commands.** The installer links `squad-devkit`, `squad-worker`,
`squad-monitor`, `squad-orchestration`, `squad-route` (the advisory router, see below),
`squad-ask` (questions between workers), and `squad-tokeneconomizer` (opt-in experimental Codex plugin manager).

### Limitations

- The guard fails open on internal errors (bad JSON, missing `jq`) and warns on
  stderr; the `squad-worker` plan gate is the hard gate.
- The guard does not see shell-based file writes (`sed -i`, redirects, `cp`);
  the manager must not use them on project files.
- An explicit target that cannot be resolved (`-C $VAR`, `cd $VAR`,
  `--git-dir`/`GIT_DIR` with variables, nonexistent paths) is denied. Only a
  `git commit` or `git push` wrapped in `bash -c`, `sh -c`, `eval` or `xargs`
  falls back to the session's current repo; otherwise run a plain
  `git -C <repo> <op>`.
- False denies are possible when a commit message mentions `git push` or
  contains quoted `;`, `&&`, or `|`, and for `git log --grep push`.
- Git invoked through a shell variable (`G=git; $G push`) or a git alias
  (`git ci`) is not detected.
- Concurrent approval appends can race, and a symlinked plan file is replaced
  by a regular file on append.
- An approval with a bare repo basename matches every repo with that name;
  prefer the absolute path form `- push: /abs/path/to/repo`.
- When several plans approve the same push, any high-risk plan among them
  requires `- review:`.
- The manager can write plans, so an approval line is only as trustworthy as
  the manager's honesty. Humans should review `## Approvals`, which the plan
  summary shows.
- Approvals do not expire; the newest approving plan wins. Remove or edit
  approval lines when the work is done.
- A reviewer run that "completed" means it ran, not that it approved; the
  manager must read its verdict before merging.
- `.claude/` is excluded from worker patches and added to `.git/info/exclude`;
  tracked `.claude/**` changes by workers are dropped.
- Only `*.md`, `*.mdx` and `*.rst` files count as docs: they skip the
  Content-Security-Policy, Authorization, API-key and `security` checks.
  Secret-looking paths (`secret`, `credential`, `password`, `private_key`,
  `token`, `.env`, auth-named files, `_headers`, `netlify.toml`,
  `vercel.json`) and private keys are checked in every file, `.txt` included.
- The manager's edit allow-list is `.squad/` inside the project,
  `$CLAUDE_CONFIG_DIR/projects/` (memory), temporary directories, and
  `SQUAD_DEVKIT_GUARD_ALLOW`. Other paths inside the project are never allowed,
  even if the project lives under a temp directory.

### Questions between workers

Workers with a shell (claude, codex, opencode, grok, agy) can talk to the squad while they
run, through `scripts/squad-ask.sh`, whose exact command is in their prompt:

```sh
squad-ask --from dev-1 --workspace <ws> --to manager "Should the retry be per request or per batch?"
squad-ask --from dev-1 --workspace <ws> --check                 # unread messages
squad-ask --from dev-1 --workspace <ws> --reply test-1 "Use fixtures/v2."
```

`--to` waits up to five minutes (`--timeout`) for the answer; without one, the
worker continues with its best judgment and states the assumption in its
report. The manager keeps a background inbox listener while workers run, so
questions reach it promptly.

CCR workers use the tools in `SQUAD_WORKER_CCR_TOOLS` (default
`Read,Edit,Write,Glob,Grep`). The worker starts the router if it isn't
listening, then runs `claude -p` with the environment from `ccr activate`. It
bypasses `ccr code`, whose running-service check can report a live router as
stopped and then time out.

Parallel workers share the repository, so the manager must give each worker
files that no other running worker edits. Workers never commit. The manager asks
you before commits, pushes, or destructive actions.

## Optional advisory router

`scripts/squad-route.sh` adapts typed-decision routing for the manager. With
`SQUAD_DEVKIT_ROUTER_URL` set, the manager sends a short redacted digest of the
task and receives the workstream, risk, complexity, whether a human must decide,
and a confidence score. The answer is advisory (shadow mode): it is recorded in
the plan, and it is accepted only at confidence 0.85 or higher, with no human
decision needed and risk below high. It never authorizes destructive actions,
security decisions, or deployments.

| Variable | Meaning |
|---|---|
| `SQUAD_DEVKIT_ROUTER_URL` | Endpoint that accepts `{model, state, questions}` |
| `SQUAD_DEVKIT_ROUTER_MODEL` | Model name sent in the request |
| `SQUAD_DEVKIT_ROUTER_KEY_ENV` | Variable holding the bearer token (default `SQUAD_DEVKIT_ROUTER_KEY`) |
| `SQUAD_DEVKIT_ROUTER_MIN_CONFIDENCE` | Acceptance threshold (default `0.85`) |

## Status line and savings

When Claude Code is the manager, the session gets a status line through
`--settings`:

- with [claude-hud](https://github.com/jarrodwatts/claude-hud), claude-hud's
  line plus the squad label through `--extra-cmd`, so you see the weekly quota
  next to the squad (the installer turns on `display.sevenDayThreshold = 0` and
  `display.usagePace = true` unless you set them);
- without a status line, the squad label alone;
- with another custom status line, nothing changes.

The label reads `squad 2 running · saved 1.2M tok (+3.4M cache) · claude workers 0.8M (+12M cache)`:
the fresh tokens (input not served from cache, plus output) that workers on
other engines processed instead of Claude during this session, plus the tokens
of any Claude workers; cache reads are shown separately because they cost far
less. Set `SQUAD_DEVKIT_STATUSLINE=0` to turn it off.

## Housekeeping

Each launch prunes finished worker runs older than `SQUAD_DEVKIT_RETENTION_DAYS`
(default 7) and then removes the oldest finished runs while `.squad/workers`
exceeds `SQUAD_DEVKIT_MAX_MB` (default 200). Running workers, plans, and reports
outside `.squad/workers` are never removed. `squad-devkit --clean` prunes on
demand, and `squad-devkit --clean-all` removes every finished run, including its live and verification log sidecars. Successful merge and discard actions are recorded in the run status. Worktree reports include the base, diff command and change counts, plus scope results when ownership was specified.

`squad-devkit --stats [--days N|--since N]` summarizes runs by engine and tier (default 30 days), including first-pass rate, rounds, tokens and duration. Below that table it prints per engine/model outcomes: runs, completed, partial, failed and stopped counts, success rate, median duration in minutes, and the recorded cost (runs with unknown cost are counted, not assumed free). It ends with the five most common failure reasons; digits are normalised, so `timed out after 45m` and `timed out after 5m` group together. A running worker has no outcome yet and is not counted. `squad-worker --stats [--since DAYS]` prints the same per engine/model table and failure digest for the current workspace, without the engine/tier table. Both resolve the workspace from `SQUAD_DEVKIT_PROJECT_ROOT` if set; otherwise they search upward for the nearest `.squad` workspace, falling back to the current directory. `squad-devkit --doctor --split-test` also opens and verifies a monitor split.

## Telegram remote

One Telegram bot controls every running squad-devkit manager on the laptop: see
the managers and their workers, send a message to one (it arrives as if typed in
its pane), get its reply after each turn, and get a note when a worker finishes
or a manager waits for input or permission. It is off until you set it up.

Setup, in 5 steps:

1. In Telegram, message `@BotFather`, send `/newbot`, and copy the bot token.
2. Run `squad-devkit telegram setup` and paste the token (input is hidden).
3. The laptop terminal prints a 6-digit pairing code. Send exactly that code to
   your bot in a private chat. Only that chat is paired; other chats are
   ignored, and setup gives up after 5 minutes without saving anything.
4. Run `squad-devkit telegram start` (`status` shows whether it runs and the
   live managers; `run` keeps it in the foreground).
5. Start managers inside herdr or tmux. A manager in a plain terminal tab still
   sends notifications but cannot receive text. Once paired, launching
   `squad-devkit` (for example after a reboot) automatically starts the daemon
   if it is not already running; set `SQUAD_DEVKIT_TELEGRAM_AUTOSTART=0` to opt out.

Phone commands:

- `/list` numbers the live managers and any active agents running in `herdr` on this machine, resolving each pane's custom alias, `herdr` pane/tab name (or `herdr/<pane_id>` fallback), status, and context (terminal title, latest user prompt for CLIs like `agy`, or workspace folder). Set `SQUAD_TELEGRAM_HERDR_DISCOVER=0` to hide non-squad `herdr` panes.
- `/new [agent] [project|-] [name]` (or `/open`) creates a new `herdr` tab and launches an allowlisted agent (`squad`/`squad-devkit` default, `claude`, `agy`, `codex`, `opencode`, `grok`). Resolves `<project>` across your project roots (defaulting to `~/.squad-devkit` when omitted or `-`), blocks workspaces listed in `telegram-exclude`, switches the current target to the new tab, and never executes arbitrary shell commands.
- `/close <n|name>` asks for confirmation via inline buttons before closing the pane/tab (`herdr pane close` / `tmux kill-pane`); pass `-f` to close immediately.
- `/<n|name> [text]` switches to a target by `/list` number, case-insensitive name/prefix (treating `_` and `-` as equivalent, e.g. `/web_app` for `web-app`), or pane ID; if `<text>` is provided, sends it right away without typing `/to`.
- `/to <n|name> <text>` sends text explicitly to a target (useful if a tab name collides with a built-in command) and makes it the current one.
- `/name <n|name> <new-name>` (or `/rename`) assigns a short persistent alias (stored in `$state_dir/aliases.tsv` and synced via `herdr pane rename` for `herdr` panes); pass `-` or `clear` to revert to the default tab/pane name.
- `/summary [n|name]` (or `/sum`, also triggered by the **📝 Tóm tắt** button) sends a concise summary of the latest result on screen (stripping tool traces and TUI chrome), with a **📄 Xem thêm (/read)** button if you want more detail. Only for panes started by squad-devkit, and the output is redacted.
- `/read [n|name]` (or `/screen`) captures and sends the full latest 35 clean lines of the pane's screen (defaults to the current target). Only for panes started by squad-devkit, and the output is redacted.
- `/key [n|name] <Enter|Esc|C-c|Tab|Up|Down|Space>` sends one allowlisted control key to the pane.
- `/plan [slug]` lists plan bundles (first 10) or shows one bundle's status table in monospace; without a slug it uses the current workspace.
- **Auto-reply & quick-action buttons:** Claude Code managers push their reply via hook; auto-discovered `herdr` panes are watched after each Telegram message and automatically send a concise summary back to Telegram once their turn finishes (`working` → `idle`/`done`/`blocked`). By default only short notices are pushed (`TELEGRAM_PUSH_CONTENT=0`); set `TELEGRAM_PUSH_CONTENT=1` to restore full (still redacted) replies. Every reply includes inline buttons (`▶ Tiếp tục`, `📄 Đọc thêm`, `⏹ Dừng (Esc)`, `📋 /list`, or `✓ Yes (y)` / `✗ No (n)` when waiting for approval). Idle "Claude is waiting for your input" notices are no longer pushed, while permission prompts still are; set `TELEGRAM_NOTIFY_IDLE=1` in `telegram.env` to bring the idle notices back. Set `TELEGRAM_NOTIFY_WAITING=0` to stop every unprompted `⏳ waiting:` push from manager Notification hooks, permission prompts included; replies to a message you sent from Telegram still arrive. Set `TELEGRAM_NOTIFY_REPLY=telegram` to push a manager's finished turn only when that turn was started from Telegram (default `all`). `TELEGRAM_REDACT=0` turns off masking of secrets, emails, phone and ID numbers before text leaves the machine; keep the default on any shared machine.
- Plain text goes to the current target. Replying to a bot message (including `/read` output) sends your text to the target that message came from.
- `/help` lists the commands. Text longer than 2000 characters is rejected.

What it never does: it runs no shell command from Telegram, transfers no files,
and serves no chat but the paired private one. Text from the phone has escape
sequences and control characters removed, newlines become spaces, and it is
typed as `[telegram] <text>` with herdr or tmux, never through a shell. The one
exception is a bare answer to a prompt (`1`-`9`, `y`, `n`, `yes`, `no`, `Y`, `N`),
which is typed as is so a Claude Code permission prompt accepts it. A reply to a
bot message goes only to the manager whose label matches exactly; `/to` also
accepts a label prefix. `setup` refuses to run while the daemon is up (stop it
first). The bot
token is read by `curl` from stdin, so it is not in `ps` or the log; the log
(`daemon.log` in the state directory, mode 600) holds event kinds and labels,
never message bodies, the token or the chat id.

#### Telegram security

**Who can use the bot.** Only the paired account, in a private chat: the daemon checks that the command comes from the paired `chat.id` and `from.id` (inline buttons too). The pairing code is shown only in the local terminal, expires in 5 minutes, and setup gives up after 10 failed attempts. A leaked bot token cannot send commands, but it can read what you send the bot and send you fake messages — revoke it in BotFather if it may have leaked.

**Data sent to Telegram.** Every message the bot sends and every outbox spool file is redacted first: private keys (including truncated ones), bot tokens, API keys, GitHub/GitLab/Slack/AWS/Google tokens, JWTs, `Bearer`/`Basic` values, `password=`/`token=`/`secret=`/`api_key=` values (including JSON `"password": "…"` and `mysql -p…`), URL credentials, email addresses, phone numbers, and 12-digit ID numbers become `[REDACTED:<kind>]`; git SHAs, UUIDs, dates, and `path:line` references are kept.

**Guard.** Every Claude Code manager started while Telegram is configured (not only `/new claude`) gets the `scripts/lib/squad-telegram-guard.sh` PreToolUse hook, appended after the existing plan guard. A deny still applies after you answer "yes" to a permission prompt, and under `--dangerously-skip-permissions`. It blocks: recursive/forced delete (`rm -rf`, `find -delete`, `git clean -f`), `sudo`/`su`, disk and system tools (`dd`, `mkfs`, `diskutil erase`, `launchctl`, `crontab`, `killall`, `osascript`), history-destroying git (`push --force`, `+refspec`, `--delete`, `reset --hard`, `branch -D`, `stash drop`/`clear`), cluster/cloud writes (`kubectl delete`/`apply`/`exec`, `helm`, `terraform apply`/`destroy`, `docker rm`/`prune`, `aws s3 cp`, `gh api -X DELETE`, …), SQL writes through DB clients and DB MCP tools, `ssh`/`scp`/`rsync host:`/`nc`, download-and-run (`curl … | sh`, `bash -c "$(curl …)"`, `eval`), uploads (`curl -T`/`-F`/`-d @file`), destructive inline interpreter code (`python -c "shutil.rmtree…"`), secret reads (`~/.ssh`, `.env` except `.env.example`, `~/.aws`, `~/.kube/config`, `.netrc`, the keychain, shell history, `telegram.env`), environment dumps (`env`, `printenv` without arguments), edits to hook/settings files (`.claude/settings*.json`, `~/.claude.json`, `~/.config/squad-devkit/`, shell rc files, LaunchAgents), and MCP tools that write (delete/create/update/approve/navigate, …). Everyday work stays allowed: reading code, tests, builds, a normal-branch `git push`, `kubectl get`/`logs`, `SELECT`, and read-only MCP tools. It fails closed on a malformed payload. Set `TELEGRAM_GUARD=0` in `~/.config/squad-devkit/telegram.env` to disable only the Telegram guard; the plan guard stays. The hook reads the file on every call (it is parsed, never sourced), so the toggle applies to sessions that are already running; a missing file, any other value, or a line with anything after the `0` keeps the guard on.

**Remaining risks.** The guard is a denylist, not a sandbox; non-Claude workers have no guard. Bot chats are Telegram cloud chats (not end-to-end encrypted) and stay on Telegram's servers and every logged-in device. Protect the account: enable two-step verification and the passcode lock, and log out unknown devices.

Keep client code off Telegram. Replies and worker results leave the laptop for
Telegram's servers, so exclude those workspaces:

- `SQUAD_DEVKIT_TELEGRAM=0` turns the remote off for one session.
- List absolute path prefixes in `~/.local/state/squad-devkit/telegram-exclude`
  (one per line) or in a `TELEGRAM_EXCLUDE=/path/a:/path/b` line of
  `~/.config/squad-devkit/telegram.env`. A manager or worker whose workspace
  is inside a listed path sends nothing, is not registered, and is hidden from
  `/list`.
- Phone copies of worker results are sent even when desktop notifications are off
  (`SQUAD_DEVKIT_NOTIFY=0` or `notify=0` in the devkit config); those settings
  only silence the desktop layer. Successful worker-done alerts are not pushed to
  Telegram (failures still are); set `TELEGRAM_NOTIFY_WORKER_DONE=1` in
  `telegram.env` to bring the success alerts back.

To stop: `squad-devkit telegram stop`. To remove it, stop the daemon and delete
`~/.config/squad-devkit/telegram.env`; with no config, the hooks and registry do
nothing. Revoke the token with BotFather's `/revoke` if it may have leaked.

## Watching workers

In a manager session, `orchestration` is the default view: the first worker opens one live `squad-orchestration` pane to the manager's right (or one orchestration window in terminals without a split API). Each manager session (each terminal tab) gets exactly one such pane and no other monitor panes: no per-worker pane and no per-sub-manager pane. Later workers reuse that pane without opening more splits. `orchestration-branches` is still accepted as a value but behaves like `orchestration` (a single pane).

The pane shows only that manager's workers and messages. Status files carry a `manager=<id>` key; when `SQUAD_MANAGER_ID` is known, a worker is shown only if its `manager=` matches, or its `parent=` chain reaches such a worker. Legacy status files without `manager=` are hidden (they appear only with `--all-managers` / key `a`, grouped under the manager inferred from the history). Messages are kept only when their sender or recipient is the manager or a shown worker.

The default `g2` swarm view (`w`) shows the active plan DAG with text states and dependency arrows, a worker card grid and `done N:` summary, the selected worker’s IN → RUN → OUT → NEXT data flow, and a conversation timeline with unanswered questions. Use `j`/`k` to cycle workers; the initial selection prioritizes questions, failures and merge reviews. The existing model legend, manager sidebar, owner/session boxes, worker cards, review return and status footer remain. The header counts active-plan tasks; each DAG task appears once with dependency references. Short panes use compact cards; below 24 rows, the DAG is limited to three rows and the data flow takes priority over cards and conversation. System conversation messages are summarised without UUIDs or absolute paths. `c` opens cards and `g` opens graph. Use `--layout list` or `SQUAD_ORCHESTRATION_LAYOUT=list` for the list view. The `graph` layout is a lifecycle flow chart, top to bottom:

1. **Header**: `● manager-2 · claude  ·  plan <active plan>  ·  ●2 running ✓5 ✗1  ·  12m  1.2M tok` (the engine comes from `SQUAD_DEVKIT_MANAGER_CLIENT`).
2. **Main lane** for the most recent plan: the manager node, then numbered worker nodes (`01`, `02`, ...) in start order, joined by edges labelled with the last verb (`brief`, `fix`, `ask`, `answer`, `done`, `failed`). Each node shows `NN name`, `role · model` and a status chip (`● running 3m`, `✓ done`, `✗ failed`, `? waiting`). Nodes wrap to further rows when the pane is narrow (it works from 48 columns up and uses up to about 160). A sub-manager's children appear as an indented mini-row under it (`└ 01 child · ✓`).
3. **Waiting on you**: workers whose last message is an unanswered QUESTION, one line each with the question and its age. Hidden when empty.
4. **Outcomes**: `Outcomes  ✓ dev-1 dev-2   ✗ dev-3` for the plan on screen.
5. **Conversation**: one line per worker, newest first, summarising its exchange with the manager (`12:03  dev-1  brief "Add CSV export" → asked "which delimiter?" → answered → done`; repeated fix rounds collapse to `fix×2`). Task ids and report paths are never printed. `SQUAD_ORCHESTRATION_FLOW_LINES` (default 6) caps the line count, which shrinks to fit the pane.
6. **History**: one line for all older plans, `History  13 earlier plans · ✓70 ✗20  (h to expand)`.
7. **Footer** with the live keys: `l layout  c cards  a all  h history  f focus  q quit`.

Keys: `l` (or Tab) cycles layouts and `g` / `w` / `c` / `t` pick graph, swarm (`--layout g2`), cards or tree directly; `p` pins the pane (cancels auto-close); `a` toggles all managers (`--all-managers`); `h` expands or collapses the older-plans list; `f` toggles focus (present) mode, which shows only the header, the main lane and the waiting group at full height (`--focus` starts in it, including with `--once`); `x` toggles seasonal Christmas decorations (also `--theme auto|christmas|off` or `SQUAD_THEME`). The `pipeline` and `tree` layouts keep their previous look with the same manager scoping. `--once` prints one frame without escape codes.

The swarm layout (`--layout g2`, key `w`) shows the manager’s latest brief, plan tasks, worker activity, tokens and review status. Cards wrap to fit the pane. Short panes use compact cards, and `j`/`k` shows live details for the selected worker. Set `SQUAD_ORCHESTRATION_ANIMATE=0` to disable motion.

In the swarm view, task titles come from the plan's `Goal:` line and the active
plan is the newest orchestration run. Outcome colours are paired with text
labels for clarity, and `done N:` reports completion. Card row 5 prioritizes
scope violations, then questions and answers, then running/idle state and
tokens, then ownership.

The `cards` layout (`--layout cards`, key `c`) shows live activity and output age, stale workers, waiting age, model tier, verification failures, merge state, scope violations and the reason for another round. Live token counts and activity are updated while a worker runs when log output changes; missing live data is simply unavailable. Cards grow with the pane width. Cards, tree and pipeline show plan task progress and token totals; unlaunched tasks appear as pending with `after <id>` dependencies. Missing or older plan/status fields are accepted.

In cards, tree and pipeline, Flow wraps message text and pins unanswered questions ahead of recent messages. `v` cycles all, questions and failures (`--flow-filter`, or `SQUAD_ORCHESTRATION_FLOW_FILTER`); `e` expands earlier worker rows (`SQUAD_ORCHESTRATION_EXPAND=1` starts expanded). `SQUAD_ORCHESTRATION_STALE_SECS` defaults to 120. These controls preserve `f` for focus and `p` for pinning.

Use `j`/`k` or the arrow keys to select a worker and `i` to toggle details; `Esc` closes details or exits zoom. `d` pages its diff, `r` its report, `s` requests a stop (confirm with `y`), and `m` opens a monitor split. These actions are disabled in `--once`. Worker completion notifications use PowerShell WinRT toasts on Windows and WSL2 when available, and `notify-send` on Linux or as a WSL2 fallback. On macOS, installs and reloads build SquadNotifier.app for clickable notifications that focus the terminal app and active pane or tab; if unavailable, notifications fall back to terminal-notifier, then osascript; set `SQUAD_DEVKIT_NOTIFY=0`, or add `notify=0` to `~/.config/squad-devkit/config`, to disable them.

`PAGER` must be a single executable name or path; embedded arguments such as `PAGER='less -R'` are unsupported.

`python3 scripts/squad-tui.py --layout dash` (also with `--snapshot`) shows a dashboard layout: worker roster, the manager's task checklist and context, one lane per worker role, an estimate of how many tokens workers read compared with what reaches the manager through their reports, a session log and a status line. The default `--layout classic` is unchanged; press `l` to switch layouts and `x` to toggle seasonal Christmas decorations while it runs (`--theme auto|christmas|off` or `SQUAD_THEME`).

**Seasonal Christmas theme.** With the default `SQUAD_THEME=auto`, live views (`squad-orchestration.sh`, `squad-tui.py`, `mods/squad-deck`, and the landing site) automatically show lightweight festive decorations during December — twinkling trees, gliding reindeer & Santa sleigh, and top-to-bottom falling snow rendered only in empty spaces — and turn off automatically from January onward. Use `SQUAD_THEME=christmas` (or `--theme christmas`) to preview in any month, `SQUAD_THEME=off` (or `--theme off`) to disable, or press `x` live in terminal views (`/deck theme auto|christmas|off` in Squad Deck, or `?xmas=1`/`?xmas=0` and the snowflake button on the landing site). `SQUAD_ASCII=1` falls back cleanly to single-column ASCII art.

When all workers in scope finish (or when no workers are running in scope), the orchestration pane automatically counts down and closes itself after `SQUAD_ORCHESTRATION_HOLD` seconds (falls back to `SQUAD_WORKER_PANE_HOLD`, default 60s; `0` disables auto-close). During countdown, the footer shows the remaining time (`closing in 42s · p keep · ⏎ close` or `Nothing running · closing in ...` when empty). Press `p` to pin the pane and stop auto-close (`pinned · q quit`), or press Enter to close immediately. If a worker starts running again, the countdown resets automatically.

To open one live monitor pane per worker instead (the first worker to the manager's right, later workers stacked below the previous one), pass `squad-devkit --view panes`, set `SQUAD_WORKER_VIEW=panes`, or add `view=panes` to `~/.config/squad-devkit/config`. Standalone `squad-worker` runs default to `panes`. `squad-devkit --doctor` reports the active view and its source (`flag`, `env`, `config`, or `default`).

squad-devkit uses the terminal the manager runs
in (`scripts/lib/squad-panes.sh`), checked in this order:

| Terminal | Detected by | How the monitor opens |
|---|---|---|
| tmux | `TMUX_PANE` | `split-window`, `main-vertical` layout (`squad-devkit --tmux` works in any terminal) |
| Orca | `SQUAD_DEVKIT_ORCA_TERMINAL` or exact `ORCA_PANE_KEY` match | `terminal split`, pane title, then focus returns to manager |
| Herdr desktop | `HC_TERMINAL_ID` | `herdr-app do pane.split` with explicit pane and `argv`, verified in `herdr-app ls`, then `pane.focus` returns to manager |
| Herdr TUI | `HERDR_ENV=1` (`HERDR_PANE_ID`) | `herdr pane split` |
| Zellij | `ZELLIJ` | Standalone runs float; manager runs require tmux because a split cannot be confirmed |
| WezTerm | `WEZTERM_PANE` | `wezterm cli split-pane`, then focus returns to the manager |
| Kitty | `KITTY_WINDOW_ID` | `kitten @ launch --keep-focus` (needs `allow_remote_control yes`; best with the `splits` layout) |
| Windows Terminal | `WT_SESSION` and `wt.exe` | splits and dashboard tabs; WSL2 launches through `wsl.exe -d "$WSL_DISTRO_NAME"` |
| iTerm2 | `ITERM_SESSION_ID` | AppleScript `split vertically/horizontally` |
| Ghostty | terminal id recorded by `squad-devkit` | AppleScript `split` |
| Anything else | | one dashboard window per manager session running `squad-monitor --all` |

Orca requires a running Orca runtime, its CLI, and `jq`. Launch with
`squad-devkit --here` from an Orca terminal: the launcher matches `ORCA_PANE_KEY`
against runtime-listed `tabId:leafId` and exports the exact manager handle once.
Alternatively, supply `SQUAD_DEVKIT_ORCA_TERMINAL` with a runtime-issued handle.
Direct `squad-worker` calls from Orca can also resolve their own pane
by matching `ORCA_PANE_KEY` in the workspace. `ORCA_CLI_COMMAND`
selects a CLI executable; dev sessions use `orca-dev` when `ORCA_DEV_REPO_ROOT`
is set. tmux retains priority. A stale previous pane falls back to the manager;
a failed or ambiguous split is never retried as a fresh request and does not
open a dashboard, since the original pane may already be running.

Herdr desktop (`HC_TERMINAL_ID`) is separate from Herdr TUI (`HERDR_ENV=1` /
`HERDR_PANE_ID`). It requires a running Herdr window, `herdr-app`, and `jq`.
Before splitting, `squad-panes` queries `herdr-app ls` and resolves
`HC_TERMINAL_ID` to a unique `.pane` and `.tab` in a local space
(`spaces[].machine` is `null` or empty); missing, ambiguous, or remote-machine
terminals fail closed without falling back to focused-pane defaults or a
dashboard. The first worker splits `right` of the manager pane and later workers
stack `down` from the previous live sibling in the same tab (reconciled against
`herdr-app ls` before mutating). Because `pane.split` has no folder flag, `cwd`
is preserved via the JSON `argv` wrapper executing the monitor script. Each
split verifies that the returned `pane` and `terminal` IDs appear in the
manager's tab in a fresh `herdr-app ls` snapshot and restores manager focus via
`herdr-app do pane.focus --pane <id>`. Uncertain mutations are never retried.
Process readiness proves the monitor script rendered, not that the pane is
visually unobscured (for example if a pane is zoomed or covered by an overlay);
local Herdr desktop 3-worker splits are verified via `herdr-app ls` and frame
capture.

### Terminal support

| Terminal | Worker monitors |
|---|---|
| tmux, Orca, Herdr, WezTerm, Kitty, Windows Terminal, iTerm2, Ghostty | native split next to the manager (table above) |
| Terminal.app, VS Code, Alacritty, Warp, and any other terminal without a split backend | `squad-devkit --here` starts the manager inside tmux (`No split support in <terminal>; starting the manager inside tmux session <name>. Detach: Ctrl-a d`) |
| the same, without tmux installed | manager runs in place; one line says how to install tmux |

Auto-tmux applies only to interactive launches (stdin and stdout are a
terminal) outside tmux. `squad-devkit --doctor` shows the detected split
backend and `Auto-tmux: yes/no (reason)`.

| Variable | Effect |
|---|---|
| `SQUAD_DEVKIT_AUTO_TMUX=0` | never auto-start tmux; run the manager in place |
| `SQUAD_DEVKIT_AUTO_TMUX=1` | auto-start tmux even when stdin or stdout is not a terminal |
| `NO_COLOR=1` | monitors and dashboards print without colour |
| `SQUAD_ASCII=1` | monitors and dashboards use ASCII instead of box-drawing and symbol glyphs |

To force tmux in any terminal, launch `squad-devkit --tmux`.

Manager workers require a confirmed split and rendered monitor before the engine starts; disabled panes or split failures fail the run and notify the manager. Use tmux when the terminal cannot split. Standalone workers retain best-effort behavior.

For standalone workers, the dashboard covers terminals without a split API: macOS Terminal.app (opened
with AppleScript), and on Linux desktops the first of `x-terminal-emulator`,
`gnome-terminal`, `konsole`, `xfce4-terminal`, or `xterm`. It also catches a
split that fails, such as Kitty without remote control. Over SSH or with no
desktop, no window opens: run `squad-monitor --all` yourself, or start the
manager with `squad-devkit --tmux`. `SQUAD_WORKER_PANES=0` turns standalone monitors off (manager workers fail)
and `SQUAD_WORKER_DASHBOARD=0` turns off only the dashboard window.

tmux, Herdr desktop (local spaces), Herdr TUI, and Ghostty are tested end to end;
the Orca, WezTerm, Kitty, iTerm2, Zellij, and dashboard paths follow
each terminal's documented API and are covered by tests with stand-in commands.

Each manager keeps at most `SQUAD_WORKER_MAX_PANES` monitor panes (default 4);
further workers run without a pane and print why (`squad-monitor --all` still
shows them), and no dashboard window opens either. The first monitor opens
a column beside the manager (Herdr keeps 60% of the tab for the manager: `pane
split --ratio` is the original pane's share) and later monitors stack inside
that column only, splitting the largest pane while both halves keep at least
`SQUAD_WORKER_PANE_MIN_ROWS` rows (default 8); a split that would leave a pane
smaller than that is refused. Herdr, WezTerm, and Kitty panes close themselves
when their monitor exits, so finished runs leave no dead pane behind.

A pane never redraws the whole screen, so it does not flicker. The header
prints once, each event is appended as it happens, and only the bottom status
line is rewritten in place:

```
dev-1 · codex (high) · role dev
Task: Fix the off-by-one in src/pager.rs::page_count
Branch: squad/dev-1 (isolated worktree)
──────────────────────────────────────────────
✗ cargo test pager  (exit 101)
✎ src/pager.rs
✓ cargo test pager
● RUNNING 01:42 · 3 calls · 1 failed · 1 file changed · … cargo clippy
```

Events are coloured by kind: commands that pass (✓) or fail (✗), file changes
(✎), tool and MCP calls (→, ⚙), and the worker's messages (»). The status line
shows elapsed time, calls, failures, changed files, turns, and the command in
progress. When the run ends, the pane prints a summary
(`✓ COMPLETED in 01:58 · 4 calls · 1 failed · 1 file changed · tokens in 39,760 (cached 7,424) · out 106`),
the merge command for worktree runs, and the start of the report, then counts
down on one line and closes 60 seconds later (any key closes it at once). Codex
reports tokens when the run finishes; claude-code-router does not report them.
Set `SQUAD_WORKER_PANE_LINGER=<seconds>` to change the delay for any monitor
(`0` closes at once, `-1` waits for Enter); `SQUAD_WORKER_PANE_HOLD` is the older
name for the same setting and stays the default for worker-launched panes. Set
`SQUAD_WORKER_PANES=0` to open no panes for standalone workers; manager workers fail. A run whose worker process ended
without updating its status shows as LOST.

`squad-monitor --all` shows one table of every run in `.squad/workers`
(worker, engine, role, state, elapsed time, calls, tokens, task), redrawn in
place every two seconds with synchronized output, so it does not flicker
either. It works in any terminal. Each run keeps `<id>-<time>.status`, `.log` (JSON events), and
`.md` (report) in that directory.

## Squad deck

The squad deck is a small Claude Code mod that docks a live dashboard of your workers inside the manager's own terminal, in the spirit of [Flightdeck](https://github.com/scasella/claude-flightdeck). Flightdeck watches a session's subagents; squad workers are separate processes, so the deck reads their `.status` files and the tail of their logs instead. It is observe-only: it makes no network call, writes nothing but its own session state, never changes the session, and has no buttons that stop or merge a worker.

`squad-devkit` starts the Claude Code manager with `--plugin-dir <devkit>/mods/squad-deck` when Claude Code is 2.1.289 or later (the mod API is early access and moves between releases; a version that cannot be read turns the deck off). Turn it off with `SQUAD_DEVKIT_DECK=0` or `deck=off` in `~/.config/squad-devkit/config`; `squad-devkit --doctor` prints `Deck: on|off (<reason>)`.

**Install as a plugin.** `scripts/install-devkit.sh` adds this repository as a Claude Code marketplace named `squad-devkit` and installs `squad-deck@squad-devkit` at user scope (Claude Code 2.1.289 or later; `--no-deck` skips it, and a failure is a warning). By hand:

```bash
claude plugin marketplace add <path to squad-devkit>
claude plugin install squad-deck@squad-devkit --scope user
```

The marketplace is a folder with a relative `source`, so the plugin is read in place from the repository: `git pull` updates it. Every new Claude Code session then has the deck; a session that is already running needs `/reload-plugins`. When the plugin is installed, the launcher does not add `--plugin-dir` (it would load twice) and `squad-devkit --doctor` prints `Deck: on (installed plugin squad-deck@<marketplace>)`.

**Progress.** Each active plan of the tab gets a row (`sample  ██████░░░░  3/5 tasks · 60%`): task ids come from the plan's `## Tasks` section (read only from `<workspace>/.squad/plans/`), a task is done when this tab has a completed run of that worker whose verify did not fail, and a plan without ids counts its own runs. Each card shows a % beside its time bar (elapsed over the status file's `timeout_seconds`) and its token bar.

A session counts as a squad session when `SQUAD_MANAGER_ID` or `SQUAD_DEVKIT_WORKSPACE` is set (the `squad-devkit` launcher sets both). A plain `claude` session in a folder with `.squad/workers` is not one, so it does not show every tab's workers. Only a squad session opens the pane, runs the refresh timer, sets the status line and draws the band. Any other session only gets `/deck`, and `/deck open` still works there.

What it shows:

- **Pane `squad`**: one card per worker of this session (runs that started at or after `SQUAD_DEVKIT_SESSION_START`, the newest status per worker id, at most the 30 newest files): a header with state, id, engine·model and role; elapsed time, tokens in/out, verify and verdict; and a dim activity line. The activity of a running worker is its last tool or text, taken from the last 16 KB of its log (claude stream-json, OpenCode json, or the last line otherwise). Below the cards sit permission chips (allowed, asked and denied checks of this session, per file, shell and other tool) and the last five Bash commands with secrets redacted (Bearer and Authorization values, `*_TOKEN=`/`*_KEY=`/`*_SECRET=`/`PASSWORD=` values, GitHub, OpenAI-style, AWS, Slack and Telegram tokens, JWTs, PEM blocks). ANSI and control characters are stripped from everything it draws.
- **Progress bars**: thin `━`/`─` bars. A card has a time bar (elapsed against the run's `timeout_seconds`, accent below 80 %, warning from 80 %, error from 95 %) and, when the run has `budget_tokens`, a token bar (tokens in + out against the budget); a finished run keeps its own colour. The band starts with a fleet bar, `squad: ━━━━━━── 3/4`, the share of this session's workers that finished.
- **Layouts**: two columns from 110 columns, one column when compact, one line per worker in mini; `auto` picks by width and height. The dock is about 30% of the terminal's width (24 to 60 columns); `/deck width <n>` (24 to 120) sets it and a bare `/deck width` goes back to the default, and dragging the pane's edge works too.
- **Band above the prompt**: `squad: 2 running · 3 done · 1 failed` plus the newest activity, on the main screen while the pane is not shown, and hidden when no worker of this tab is running (or ended in the last minute).
- **Status line**: `squad 2▶ 3✓ 1✗`, cleared when no worker is running.

**One deck per tab.** Each tab shows only its own workers: when `SQUAD_MANAGER_ID` is set, the deck keeps the runs whose status file has the same `manager=` line (the 30-run cap counts that tab's runs). A session not started by squad-devkit has no manager id and shows every run of the session.

**When it opens.** The pane opens when a worker of this tab runs, and closes 60 seconds after the last one stops. The band and the status line follow the same rule: they show only while a worker runs or within 60 seconds after, and are cleared otherwise. `/deck` (or `/deck open`) opens it at any width and pins it, so it stays open; `/deck close` unpins and closes it, `/deck layout auto|compact|wide|mini` sets the layout, and `/deck theme auto|christmas|tet|off` controls the seasonal theme (`auto` draws the Christmas sky on Dec 1–25 and the Tết sky on Dec 26–31 and in January–February, and stays off otherwise). If you close the pane yourself (its mark or Esc) it is unpinned and does not reopen until a new worker starts. Claude Code seats a pane nobody asked for only from 144 columns (110 once you have opened it yourself); below that only the band shows. Data refreshes every two seconds while a worker runs or the pane is open, and every ten seconds otherwise.

**Seasonal theme.** `theme=auto` (the default) draws the Christmas sky on Dec 1–25 (a single-line band above the prompt, vertical snowfall inside the pane, and a gliding reindeer and Santa sleigh) and the Tết sky on Dec 26–31 and in January–February (falling blossoms, flashing fireworks, a gliding `🦁🧨🧧💰` sprite, and a `Chúc Mừng Năm Mới · Happy New Year` band; the status line uses a 🧧 prefix). `SQUAD_THEME=christmas|tet|auto|off` (or `theme=` in the config, environment wins) switches it immediately, and `/deck theme auto|christmas|tet|off` sets it for one session; `tet` also accepts `lunar`, `newyear`, and `new-year`. The animation runs on its own lightweight ticker, separate from the 2-second data refresh: it advances only the `frame` atom (no file read, no subprocess, no IPC), only while the band or the pane rendered, and stops when the theme is off. `SQUAD_THEME_FPS` (1–4, default 2 = 500 ms) sets its frame rate; it is read once per session.

The workers directory is `$SQUAD_DEVKIT_WORKSPACE/.squad/workers`, or `<session directory>/.squad/workers` when that is unset. Test the mod with `claude plugin validate mods/squad-deck` and `claude plugin test mods/squad-deck`.

## Upgrading from the four-pane setup

The launcher no longer starts `dev-1`–`dev-3` panes. If a tmux session from the
old layout is still running, the launcher refuses to reuse it and prints the
`tmux kill-session` command; stop it once its work is saved. Role files that
lack the template line are kept as they are; replace them with the files in
`templates/devkit/` to get the new manager instructions.

### Opt-in YOLO sessions

`squad-devkit --yolo --manager codex` starts a session with native engine
permission bypass; workers started by that manager inherit it. Claude, Codex,
and AGY workers are supported. `squad-worker dev-1 --engine claude --yolo --brief "Run the checks"`
opts in a single worker independently. Without opt-in, existing behavior is unchanged.

The session boolean `SQUAD_DEVKIT_YOLO=1` carries opt-in through here, tmux,
Ghostty, and manager fallback; `0` disables inheritance. It is never saved to
configuration. Unsupported engines reject YOLO. YOLO conflicts with worker
`--sandbox` and `SQUAD_WORKER_SANDBOX=1`; omit YOLO to use sandboxing.
YOLO bypasses engine permission prompts and sandboxing only. The squad-worker
plan gate and merge review gate still apply to every engine. The manager guard
hook is installed only for Claude managers on machines with jq; it relies on
Claude Code honoring PreToolUse denies in bypass mode, which squad-devkit does
not test. Codex and AGY managers have no guard hook. A YOLO manager cannot start
workers on engines without YOLO support (opencode, grok, ccr) unless
SQUAD_DEVKIT_YOLO=0.
Claude uses `--dangerously-skip-permissions` with session sandboxing disabled,
Codex uses `--dangerously-bypass-approvals-and-sandbox`, and AGY uses
`--dangerously-skip-permissions` without `--sandbox`.

Use only in an environment you trust: this bypasses engine permission checks
and engine sandboxing, not OS/admin restrictions. Conversational instructions
are not permission controls. No global settings or role instructions change.
An existing tmux session keeps its original mode; exit it before changing modes.

### Worker model selection

`--model NAME` overrides `SQUAD_WORKER_<ENGINE>_MODEL` (uppercase engine:
`CLAUDE`, `CODEX`, `OPENCODE`, `GROK`, `AGY`, `CCR`). Empty environment values
use the default: Claude uses `haiku`; other engines use their CLI default.
Codex `--profile` selects a configuration profile, not a model; an explicit
model overrides the profile's model. Model names come from the installed CLI
and provider; no fixed model catalog is assumed.

CCR uses its router default. Model overrides (flag or environment) are rejected:
router/provider mapping cannot be guaranteed by forwarding Claude's `--model`.
Configure the router separately or use `--engine claude --model NAME`.

Startup stderr, `squad-worker --list`, individual monitors and the dashboard
show requested selection, its source, and actual model evidence separately.
Status retains `model` for compatibility and adds `requested_model`,
`model_source` (`flag`, `tier-environment`, `environment`, `builtin`, `cli-default`, `router-default`),
and `actual_model`. Claude/CCR structured assistant and result model-usage
fields supply reported models (comma-separated when multiple); status refreshes
while running and persists the evidence on completion or failure. Init selection aliases are excluded from actual evidence.
This configuration does not prove which model actually executed. A router's
reported alias may not identify its upstream provider. Other engines currently
remain `actual=unknown`: requests, profiles and free-form text are not proof.
Old status files display unknown provenance/actual model. No credentials or
router configuration are inspected for model discovery.

### Worker capability tiers and local catalog

Assign concrete models supported by your installed provider; these are capability
policy mappings, not correctness, availability, pricing or subscription guarantees.
Use setup to choose models from your installed providers:

Run `squad config workers` after `squad init` to choose models by friendly name
and exact ID, assign fast/balanced/strong tiers, and choose supported reasoning
effort independently. Terminal init offers setup; scripted init never fetches
models or waits for input. Re-init preserves selections. Setup reviews changes
before saving `.squad/worker-models.json`; `q` or EOF cancels without replacing it.

Discovery uses installed `codex debug models`, with bounded
child processes and no inference. Refresh, retry, or choose an explicitly labeled
cached list with its source and timestamp (lists over seven days old say stale).
Codex output is marked refresh unconfirmed unless its cache timestamp advances;
its `models_cache.json` is a fallback only. Catalogs do not verify account access.
Other engines explain unsupported discovery; Claude aliases and CCR routing remain.
No credentials or shell/provider configuration are read or changed by setup.

```sh
squad config workers
squad-worker --models                       # installed engines; JSON, no paid calls
squad-worker --models --engine codex        # known engine, even if not installed
squad-devkit --workers codex,claude          # manager sees only enabled installed candidates
squad-worker dev-1 --engine codex --model-tier balanced --brief 'Implement the bounded fix and run its tests'
squad-worker review-1 --engine codex --model-tier strong --model 'your-explicit-model' --brief 'Review the public contract change'
```

`--model` wins over tier configuration. Tiers resolve
`SQUAD_WORKER_<ENGINE>_MODEL_<FAST|BALANCED|STRONG>`; only balanced may fall back
to `SQUAD_WORKER_<ENGINE>_MODEL`. Next comes the saved tier in local JSON,
then Claude's otherwise unmapped tiers use
`haiku`, `sonnet`, `opus`. Without a tier existing behavior is preserved, including
Claude's `haiku` default. Other unmapped tiers fail before task/worktree creation;
CCR rejects tier and model overrides because its router selects the model.
Model names reject control characters. Catalog `candidate` is configured or built-in,
`null` means unresolved/default, and `provider_availability` is always `unverified`.
Catalog mode never creates tasks/worktrees or launches engines. Use
`squad-worker --models --project DIR` to inspect an external project's mappings.
Both launch and catalog search project ancestors first, then the squad workspace;
the first worker-models.json found supplies the saved tiers. Saved effort applies
only when that saved model wins: Codex gets `-c model_reasoning_effort="VALUE"`. Environment/explicit model overrides use CLI effort defaults.
Codex uses its CLI configuration unless `--profile` or
`SQUAD_WORKER_CODEX_PROFILE` explicitly selects a profile; tier is never effort.
Devkit warns about missing supported tiers for selected, installed engines.

Managers triage task/risk/complexity first: fast for mechanical/docs low-risk work,
balanced for normal bounded implementation/debug/tests, strong for high-risk,
complex, uncertain-root-cause, security or public-contract work. The strongest
applicable criterion wins, even for mechanical/docs edits; prefer the cheapest
worker that meets the required bar. Choose tools first
(MCP requires Codex), then a mapped model; record engine/model/tier/profile/reason
in plan and brief. Profiles are not models. Never choose disabled/unmapped
candidates or silently downgrade; escalate failed rounds, use another capable
enabled engine, or report the required mapping. Router advice cannot override
safety/quality policy. Status and monitor labels add `model_tier` while preserving
requested and actual model evidence separately.

### Pre-plan scouting with cheap models (`--role scout`)

Instead of spending expensive manager context finding files, searching symbols, and reading code before planning, managers can launch `--role scout` workers:

- **Pre-plan & no-worktree:** `--role scout` is exempt from the manager `--plan` gate (so it can run during step 2, Investigate, before `.squad/plans/<name>.md` is written) and runs in place without a git worktree. Explicit `--plan FILE` still validates and applies the high-risk tier floor.
- **Engine-level read-only:** Claude scouts receive `Read,Glob,Grep` (no `Edit`, `Write`, or `Bash`), `ccr` receives `Read,Glob,Grep`, Codex runs with `--sandbox read-only`, and OpenCode uses its `plan` agent.
- **Omit `--engine` for automatic cheap selection:** When `--engine` is omitted for `--role scout`, `squad-worker` resolves the first available target in this order:
  1. Explicit scout override: `SQUAD_WORKER_SCOUT_ENGINE` / `SQUAD_WORKER_SCOUT_MODEL` (or `scout_engine=` / `scout_model=` in `~/.config/squad-devkit/config`, or `squad-devkit --scout ENGINE[:MODEL]`).
  2. Enabled engine with an explicit (non-builtin) `fast` tier mapping (`tier-environment` or `.squad/worker-models.json`) in cheap-first order: `opencode`, `codex`, `claude`, `grok`.
  3. Configured `ccr` (when `~/.claude-code-router/config.json` exists).
  4. Built-in `claude` `fast` tier (`haiku`).
  5. Fallback to the first enabled installed engine (`opencode`, `codex`, `ccr`, `grok`).
- **Examples:**
  - `squad-devkit --scout claude:haiku` or `squad-devkit --scout opencode:luna`
  - `SQUAD_WORKER_SCOUT_ENGINE=opencode SQUAD_WORKER_SCOUT_MODEL=luna squad-worker scout-1 --role scout --brief 'Find auth callers'`
  - `squad-devkit --scout ccr` (uses the cheap model configured in `ccr`)
  - Or configure `codex` `fast` tier via `squad config workers` and omit `--engine`.
- **Timeout:** Scout runs default to 10 minutes (`SQUAD_WORKER_SCOUT_TIMEOUT`, overridable with `--timeout` or `SQUAD_WORKER_TIMEOUT`).

## Highlights

- **Plans like a senior team.** Every request is triaged by risk and complexity, then planned from
  five angles: principal engineer, engineering manager, tech lead, QA, and end user.
- **Right worker for the job.** Workers are chosen by trust and cost (`claude` > `codex` > `opencode`,
  `grok` > `ccr`), using the smallest model that fits the brief.
- **The manager owns the outcome.** Reports are checked against `git diff` and verification
  commands; defects go back with `path:line` detail, escalating models if needed.
- **Workers can push back.** Workers question ambiguous briefs or propose better approaches with
  `squad-ask` instead of guessing.
- **Isolated by default.** Editing workers get their own git worktree and branch, so parallel tasks
  never overwrite each other; the manager merges changes cleanly.
- **Nothing hangs.** Workers run with time limits and stall detection; failures report back for
  reassignment or re-runs.
- **Live visibility.** One orchestration pane per manager (lifecycle flow chart, closes itself
  when idle) or one pane per worker; supported in tmux, Orca, Herdr, WezTerm, Kitty, iTerm2,
  and Ghostty.
- **Lean by design.** Instructions live in system prompts, MCP servers stay off until requested,
  and a Codex manager takes over if Claude hits usage limits.

## Demos

**Setup wizard** — Detect installed AI CLIs and configure preferences (`squad-devkit --setup`):

![Setup wizard](../assets/demo/setup-wizard.gif)

**Orchestration view** — Live lifecycle flow chart and worker details (`g` graph, `c` cards, `t` tree, `j`/`k` select, `i` details, `a` all managers, `p` keep open):

![Orchestration view graph/pipeline/tree](../assets/demo/orchestration-graph.gif)

**Hierarchy mode** — Root manager delegates independent areas to sub-managers (`1`–`9` zoom, `Esc` return):

![Hierarchy mode](../assets/demo/hierarchy.gif)

**Classic panes (`--view panes`)** — Dedicated split monitor pane for each running worker:

![Classic panes](../assets/demo/panes.gif)

Regenerate with `vhs scripts/demo/<name>.tape`.

## Configuration reference

Environment variables that tune a run. Related settings appear in the sections above.

`.squad/prices.json` optionally sets per-model USD prices per million tokens; copy `templates/devkit/prices.json.example` and fill its `input`, `cached_input`, and `output` rates. Missing prices leave cost `unknown`.

| Variable | Default | Purpose |
|---|---|---|
| `SQUAD_DEVKIT_MANAGER` | saved choice, else `claude` | Manager CLI for a run (`--manager`) |
| `SQUAD_DEVKIT_PERMISSION_MODE` | `auto` | Claude Code permission mode for the manager |
| `SQUAD_DEVKIT_FALLBACK_MANAGER` | `codex` | Manager that takes over when Claude Code hits a limit (`none` disables) |
| `SQUAD_DEVKIT_RETENTION_DAYS` | `7` | Days to keep finished worker runs |
| `SQUAD_DEVKIT_MAX_MB` | `200` | Size cap for `.squad/workers` |
| `SQUAD_DEVKIT_STATUSLINE` | `1` | `0` turns off the squad status-line label |
| `SQUAD_DEVKIT_NOTIFY` | `1` | `0` (or `notify=0` in config) disables desktop notifications; a non-empty variable wins over the config |
| `SQUAD_DEVKIT_NOTIFY_BACKEND` | `auto` | macOS backend: `auto`, `app`, `terminal-notifier`, or `osascript` |
| `SQUAD_DEVKIT_NOTIFY_APP` | `$XDG_DATA_HOME/squad-devkit/SquadNotifier.app` | Override the notifier app path (defaults to `~/.local/share` when `XDG_DATA_HOME` is unset) |
| `SQUAD_DEVKIT_NOTIFY_BUNDLE_ID` | inferred | Override the terminal app bundle ID |
| `SQUAD_DEVKIT_SKIP_NOTIFY_APP` | unset | Set to a truthy value to skip the macOS notifier build during installation and reload |
| `SQUAD_DEVKIT_DECK` | `1` | `0` (or `deck=off` in config) keeps the [squad deck](#squad-deck) mod out of the Claude Code manager |
| `SQUAD_WORKER_CLAUDE_MODEL` | `haiku` | Default model for Claude workers |
| `SQUAD_WORKER_CODEX_PROFILE` | CLI configuration | Default Codex profile for workers |
| `SQUAD_WORKER_TIMEOUT` / `SQUAD_WORKER_STALL` | `45` / `10` | Minutes before a run is stopped / counted as stuck |
| `SQUAD_WORKER_SCOUT_ENGINE` / `SQUAD_WORKER_SCOUT_MODEL` | unset | Explicit engine (and optional model) used when `--role scout` omits `--engine` |
| `SQUAD_WORKER_SCOUT_TIMEOUT` | `10` | Default timeout in minutes for `--role scout` workers |
| `SQUAD_WORKER_VIEW` | `orchestration` (manager) / `panes` (direct) | Worker progress view: `orchestration` (one live flow view) or `panes` (one split per worker; `--view`, or `view=` in config) |
| `SQUAD_LEARN_LOCK_TIMEOUT` | `60` | Seconds to wait for the approved knowledge-store lock |
| `SQUAD_WORKER_VERIFY_TIMEOUT` | `10` | Minutes allowed for `--verify` |
| `SQUAD_WORKER_BRIEF_VERIFY` | `1` | `0` disables running the brief's `## Verification` commands after a run |
| `SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT` | `300` | Seconds allowed per brief verification command |
| `SQUAD_WORKER_PARTIAL` | `1` | `0` records runs that exit 0 but are not done as `completed` instead of `partial` |
| `SQUAD_WORKER_BRIEF_LINT` | `warn` | Missing brief sections: `warn`, `strict` (exit 2), or `off` |
| `SQUAD_WORKER_NOTIFY` | unset | `exit` (exported for Claude Code managers) skips the worker's own completion and failure inbox messages |
| `SQUAD_WORKER_REPORT_LINES` | `40` | Maximum report lines printed by a worker |
| `SQUAD_ORCHESTRATION_HOLD` | `SQUAD_WORKER_PANE_HOLD`, else `60` | Seconds before an idle orchestration pane closes itself (`0` = never) |
| `SQUAD_THEME` | `auto` | Seasonal UI theme across orchestration, `squad-tui.py`, and `squad-deck`: `auto` (Christmas on in December, off in Jan–Nov), `christmas`, or `off` |
| `SQUAD_DEVKIT_TELEGRAM` | `1` (when paired) | `0` disables [Telegram remote](#telegram-remote) for a session |
| `SQUAD_TELEGRAM_HERDR_DISCOVER` | `1` | `0` disables auto-discovery of non-squad agents running in `herdr` |
| `SQUAD_WORKER_PANE_HOLD` | `60` | Older name for the linger delay of a finished monitor pane (`panes` view), and the default for `SQUAD_ORCHESTRATION_HOLD` |
| `SQUAD_WORKER_PANE_LINGER` | `SQUAD_WORKER_PANE_HOLD`, else `15` | Seconds a finished monitor pane stays open; any key closes during the countdown, `0` closes at once, `-1` waits for Enter |
| `SQUAD_WORKER_MAX_PANES` | `4` | Maximum live monitor panes per manager; further workers run unpaned |
| `SQUAD_WORKER_PANE_MIN_ROWS` | `8` | Minimum rows a pane must keep when a monitor is stacked into it |
| `SQUAD_WORKER_WORKTREE` | `auto` | `0` disables git worktree isolation |
| `SQUAD_WORKER_SANDBOX` | `1` | `0` disables engine sandbox (Codex and Claude workers) |
| `SQUAD_DEVKIT_ROUTER_URL` | unset | Optional advisory triage router for `squad-route` |

`squad-devkit --clean` prunes old worker runs on demand and `--clean-all` removes every finished run.
Full reference: [docs/squad-devkit.md](./squad-devkit.md).

## Project status

squad-devkit 1.0 runs daily on macOS with Claude Code as the manager and Codex
and ccr workers. What has been verified end to end, and what is still
experimental:

| Area | Status |
|---|---|
| Claude Code manager, Codex and ccr workers, worktrees and merging | Verified in real runs |
| Monitor panes in Herdr desktop (`herdr-app`, local spaces), Herdr TUI, tmux, and Ghostty | Verified in real runs |
| Codex manager fallback when Claude Code hits a limit | Handoff verified with a simulated limit error |
| Claude workers | File edits verified; shell commands rely on Claude Code's sandbox |
| `grok`, `agy` workers; `agy`, `gemini`, `grok`, `opencode` managers | Experimental: built from each CLI's documentation, covered by tests with stand-in CLIs |
| Panes in Orca, WezTerm, Kitty, iTerm2, Zellij; dashboard in Terminal.app and Linux desktops | Experimental: built from each terminal's documented API, covered by tests with stand-in commands |
| Linux | Covered by CI (Ubuntu); real-world reports welcome |

If you try an experimental path, please report what worked or failed in an
[issue](https://github.com/bthanhtung/squad-devkit/issues/new/choose).

## FAQ

**Why not just use Claude Code subagents?**
Subagents run inside your Claude Code session on Claude models, so every task draws from the same
quota. squad-devkit keeps Claude for planning and review and sends the bulk of the work to other
engines (Codex, cheap ccr models), each in its own process and git worktree, with a time limit and
a live pane you can watch or stop.

**How many tokens does it actually save?**
Two measured examples: a trivial edit by a Codex worker costs about 18k tokens instead of 52–98k,
because workers start with MCP servers off; and the earlier setup with three always-on workers
burned about 1M tokens polling before any work arrived, which on-demand workers avoid entirely.
The status line shows the running total for your own session. See
[Why this saves tokens](./squad-devkit.md#why-this-saves-tokens).

**Do I need Claude Code?**
No. It is the default and best-tested manager, but Codex, Gemini CLI, Grok, Antigravity, and
OpenCode can manage too (`squad-devkit --setup`).

**Can a worker break my repository?**
Editing workers never touch your working tree. They work on a `squad/<id>` branch in
`.squad/worktrees/`, and nothing reaches your files until the manager (or you) runs
`squad-worker --merge`, which leaves the changes uncommitted for review.

**Windows?**
Use Git Bash/MSYS2 with native `squad.exe`, or install and run the tools inside WSL2.

## Optional TokenEconomizer Codex integration (experimental)

`squad-devkit` provides an opt-in, experimental Codex plugin manager (`squad-tokeneconomizer`)
for [microsoft/TokenEconomizer](https://github.com/microsoft/TokenEconomizer) (`Apache-2.0`,
pinned commit `583fff78bf504b59d542f953c31e87d01d02ab42`). Default `install-devkit.sh`
and worker launches remain unchanged and perform no TokenEconomizer network calls or plugin
registrations.

```sh
scripts/install-devkit.sh --with-tokeneconomizer   # optional during devkit install (warns on failure)
squad-tokeneconomizer install [--repo PATH]         # standalone install (+ optional repo-scoped defaults)
squad-tokeneconomizer status [--json]               # read-only state, pin, Codex PATH/Python check
squad-tokeneconomizer disable                       # remove devkit-owned Codex plugin registration only
squad-tokeneconomizer uninstall                     # remove devkit-owned plugin, marketplace, and cache
```

### Ownership, configuration, and safety

- **Devkit-owned cache:** The pinned checkout and `ownership.json` live under
  `${XDG_CACHE_HOME:-~/.cache}/squad-devkit/tokeneconomizer` (override with
  `SQUAD_TOKENECONOMIZER_CACHE_DIR`). Official `codex plugin` commands manage Codex
  registration without editing Codex TOML directly. Symlinked managed paths
  (including broken symlinks) and dirty/untracked upstream checkouts are rejected
  before mutation. Re-running `install` refreshes the cached Codex plugin on pin
  changes or disabled registrations.
- **No global config side effects:** Installing never modifies
  `${TOKENECONOMIZER_HOME:-~/.tokeneconomizer}/config.json`. Pass `--repo PATH` to set
  missing repo-scoped preferences (`microskills=envfacts`, `toolprune=propose`,
  `loopguard=on`) for that repository only; existing preferences are never overwritten.
- **Preserved user state:** `disable` and `uninstall` act only on registrations proven
  to be owned by `squad-devkit` for the current canonical `CODEX_HOME`, fail closed
  without clearing ownership when Codex plugin discovery fails or when `ownership.json`
  has a missing/invalid `codex_home`, report `unowned` and refuse mutations when
  `ownership.json` belongs to a different `CODEX_HOME` (preserving the marker, cache,
  and both profiles), preserve a shared marketplace along with its checkout and
  ownership marker while other plugins reference it, and leave user-owned clones,
  plugins, marketplaces, and learned data under `~/.tokeneconomizer` intact.
- **Read-only status and doctor integration:** `squad-tokeneconomizer status` and
  `squad-devkit --doctor`'s TokenEconomizer check never execute `codex` (not even
  `codex --version`, which can create `$CODEX_HOME/tmp/arg0-*` files) and inspect
  the pinned checkout with `GIT_OPTIONAL_LOCKS=0` so `.git/index` and `.git` mtimes
  stay unchanged. In read-only mode, Codex presence is discovered via `PATH`
  (`command -v codex`) with `codex_version` and `codex_compatibility` reported as
  `"unprobed"` when found (or `"missing"` when absent), while `install`, `disable`,
  and `uninstall` run full `codex --version` and `codex plugin` JSON checks. They
  inspect local ownership, checkout cleanliness/pin, and `$CODEX_HOME/config.toml`
  conservatively (reporting `registration_state: "unknown"` when unconfirmed), report
  absent/disabled integrations as optional, and report active installations as
  `registered_unverified` (`[INFO]`) or `unsupported` (`[WARN]`) without failing
  ordinary doctor checks.

### Known limitations and compatibility

- **Ephemeral Codex workers (`codex exec --ephemeral`):** `squad-worker` runs Codex
  with `--ephemeral` (no session rollout files written to disk). Upstream
  TokenEconomizer's `SessionEnd` fold requires a readable rollout file and records
  `transcript unreadable` when none exists, so ephemeral worker cross-session learning
  (`microskills`, `toolprune`, and usage accounting) is unavailable. `--ephemeral` is
  preserved by `squad-devkit`; upstream hooks fail open (`{}` on exit 0) and do not
  gate worker launches. Interactive Codex manager sessions (`squad-devkit --manager codex`)
  persist rollouts and may benefit once hooks are approved.
- **Worktree identity:** Upstream TokenEconomizer canonicalizes git worktrees by
  normalized `origin` remote (or main checkout via `.git` `commondir`). However,
  `toolprune=auto` writes per-checkout `.codex/config.toml` files in trusted checkouts,
  which fresh worker worktrees are not and which `worktree_patch` does not exclude;
  keep `toolprune=propose`.
- **CLI and Python prerequisites:** Upstream documents Codex `0.153.1`–`0.164.0` and
  requires Python `>= 3.10` (or `TE_PYTHON`). Newer Codex releases (such as `0.169.0`)
  are probed for `codex plugin` JSON contracts and reported as `registered_unverified`
  until interactive `/hooks` approval (`Trust all and continue`) and live execution are
  verified.

### Manual A/B pilot procedure (no measured savings claimed)

No token savings are claimed for `squad-devkit` workloads without measurement. To
evaluate TokenEconomizer manually on a non-ephemeral Codex pilot:

1. Verify `squad-tokeneconomizer status` and approve hooks interactively in the pilot
   repository via `/hooks` -> `Trust all and continue`.
2. Run matched A/B tasks (control without plugin vs. treatment with plugin) using the
   identical model, reasoning effort, and repository starting state.
3. Account for total cost across manager, workers, retries, and plugin side calls
   (proposer/judge), separating cached input, uncached input, and output tokens.
4. Require quality parity on acceptance tests; only promote beyond experimental if net
   cost per accepted task improves by at least 10%.
