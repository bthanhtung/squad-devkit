# Changelog

All notable changes to squad-devkit are documented here. The `squad` CLI
itself follows the upstream [mco-org/squad](https://github.com/mco-org/squad)
releases.

## [Unreleased]

### Added
- Telegram flags in `telegram.env`: `TELEGRAM_NOTIFY_WAITING=0` stops every waiting push from manager hooks (permission prompts included), `TELEGRAM_NOTIFY_REPLY=telegram` pushes a finished turn only when it was started from Telegram, and `TELEGRAM_REDACT=0` sends text unmasked (personal machine only). Defaults are unchanged.
- Built-in `writer` role for prose people will read (posts, page copy, announcements, scripts): friendly and close, yet deep, polished and sharp, with diplomatic tact and journalistic discipline, and explicit rules against AI-sounding filler and invented material. The manager role assigns such work to it and shows the human the draft before publishing. Shell completions now also offer `qa-po`.
- Built-in `qa-po` role: a read-only QA-QC + BA-PO review of a dev worker's diff (acceptance met/not met, edge cases, severity, `Verdict: PASS|FIX|ASK-PO`); the manager role runs it before merging moderate- and high-risk work.
- Squad deck Tết / New Year seasonal theme: `auto` now draws the Christmas sky on Dec 1–25 and the Tết sky from Dec 26 to the end of February (falling blossoms, flashing `🎆`/`🎇` fireworks, a gliding `🦁🧨🧧💰` sprite, a `Chúc Mừng Năm Mới · Happy New Year` band and a `🧧` status-line prefix). `/deck theme auto|christmas|tet|off` (`tet` aliases `lunar`, `newyear`, `new-year`, case-insensitive) selects it for one session.
- Workers run the brief's `## Verification` commands after a successful engine run when no `--verify` or `--gate` was given: fenced or `$ ` command lines (at most 10), each bounded by `SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT` (default 300 seconds). The report gains `## Auto-verification (p/t passed)`, the status file records `brief_verify=p/t`, and the completion message ends with `Verify: p/t passed.` or `Verify: FAILED x/t.`; `SQUAD_WORKER_BRIEF_VERIFY=0` disables it. An explicit `--verify`/`--gate` still decides alone.
- Runs that exit 0 without being done are recorded as `partial`: failed brief verification, a report that says it is incomplete, or no verification evidence. A partial run keeps its task open, reports `finished task … PARTIAL (<reason>)`, refuses `--merge`/`--merge-if-green`, appears as `PARTIAL` in the monitor and keeps `partial` in the plan bundle ledger. `SQUAD_WORKER_PARTIAL=0` disables the state.
- `squad-devkit --stats [--days N|--since N]` adds a per engine/model table below the engine/tier summary: runs, completed, partial, failed and stopped counts, success rate, median duration in minutes, recorded cost with unknown-run counts, and the five most common failure reasons (digits normalised, so timeouts group). `squad-worker --stats [--since DAYS]` prints the same table and digest for the current workspace.
- `squad-worker` lints a brief for `Files you own`, `Acceptance` and `Verification` (read-only roles only need `Acceptance`; fix and continue rounds are skipped): `SQUAD_WORKER_BRIEF_LINT=warn|strict|off`.
- Plan bundles: `.squad/plans/<slug>/` keeps `plan.md`, each run's brief, sub-plan and evidence, and a `ledger.tsv` row per run end and per merge or discard. `squad-devkit plan new|list|use|current|status|tidy|handoff` manages them, `squad-worker --plan-bundle SLUG` (or `SQUAD_PLAN_BUNDLE`) records a run, and each manager keeps its own current bundle (`.current-<SQUAD_MANAGER_ID>`). Writes stay local: `handoff.md` is redacted and makes no network request, and `plan tidy` moves only loose plan files older than `--days`.
- Telegram `/plan [slug]` lists plan bundles or shows one bundle's status in monospace.
- `squad-devkit tabs [--json]` lists running manager sessions with their pane and Claude Code session ID, and marks a tab stale when a file it read at startup changed after it started (role prompt, installed template, config, `telegram.env`, `CLAUDE.md`), naming the changed files. `squad-devkit relaunch [--stale|--all|<manager-id>...] [--dry-run] [--yes]` types `/exit` into idle stale herdr tabs and reopens each one with its own `squad-devkit --resume <session-id>`, skipping the caller, working agents and tabs without a validated session ID, and never killing a process. `squad-devkit --continue` and `--resume <session-id>` resume a Claude Code manager conversation and exit 2 for any other manager.

### Removed
- Removed agy as a worker engine: Antigravity blocks CLI calls from other AI agents. agy remains available as a manager. A saved `workers=` or `SQUAD_DEVKIT_WORKERS` that names agy is ignored with a one-line note; `squad-worker --engine agy` and `squad-devkit --workers agy` exit 2. Sub-managers run on `claude` or `codex`, and their children default to `opencode`.

### Behaviour changes
- The squad deck no longer treats a session as a squad session only because its folder has `.squad/workers`, so plain `claude` tabs do not show every manager's workers.
- A Claude Code manager receives one completion message per run: the manager launcher exports `SQUAD_WORKER_NOTIFY=exit`, so the worker skips its own `completed`, `PARTIAL`, `failed` and `stopped` `squad send` calls while the background Bash exit still shows the report; questions still reach the manager inbox.
- Claude workers launched with `--role researcher` now get the `WebSearch` and `WebFetch` tools, pre-approved for headless runs; their shell stays sandboxed.

- The swarm view uses plan Goal titles, labeled outcome colors and a completion count; card row 5 prioritizes scope violations, questions/answers, activity/tokens, then ownership.
- The default swarm view (`w`) keeps its original manager/owner frame while integrating a nonduplicating plan DAG, selected worker data flow and summarised conversation; task counts exclude workers outside the active plan.
- High-risk or high-complexity plans require an approved strong reviewer run on the plan before editing workers launch; attempt 3 prints a strong reviewer diagnosis command.
- The squad deck (0.3.0) is per tab: it shows only the workers whose status `manager=` matches the tab's `SQUAD_MANAGER_ID`, opens its pane when a worker runs and closes it 60 s after the last one stops (`/deck open` pins it), and the band and status line show only while a worker runs.
- The squad deck (0.4.0) shows real progress: a bar per active plan (`3/5 tasks · 60%`, from the plan's `## Tasks` ids and this tab's runs), and a % beside each worker's time and token bar (elapsed over `timeout_seconds`, 45 min or 10 for scout when an old status file has none).
- Manager instructions put the per-session manager ID in a short final block, so manager tabs share the prompt cache instead of each writing ~20k tokens of fresh cache on the first turn.
- Reviewer workers are read-only at the engine level (Claude/ccr without Edit/Write, Codex `--sandbox read-only`, OpenCode `--agent plan`); they run in place on the project, so a prompt alone was not enough.
- High-risk plans refuse launches below the strong tier unless `--tier-reason` is provided; children of sub-managers are exempt and record the reason in `tier_override`.
- Printed reports and task summaries are capped at `SQUAD_WORKER_REPORT_LINES` (default 40); verification results appear first.
- Fix runs reuse the worktree and receive the previous round's report and diff stat.
- The manager prompt lists mapped models as text.
- `TELEGRAM_GUARD=0` in the Telegram env file is read on every hook call (parsed, never sourced), so it disables the guard for sessions that are already running; a missing file, any other value, or a line with extra content keeps the guard on.
- `notify=0` in the devkit config file silences desktop notifications, matching `view=` and `deck=`; a non-empty `SQUAD_DEVKIT_NOTIFY` wins over the config, and Telegram phone copies are still sent.

### Security
- Outbound Telegram text and every outbox spool file are redacted before sending, stripping private keys, API keys, tokens, JWTs, `Bearer`/`Basic` values, credentials, emails, phone numbers, and ID numbers.
- Telegram pushes only short notices by default (`Finished a turn. Tap Summary or /read to view.`, herdr `<label> finished.` / `<label> needs your input.`, worker alerts); set `TELEGRAM_PUSH_CONTENT=1` to restore full (still redacted) replies.
- `/read` and `/summary` (and their buttons) only work on panes started by squad-devkit, and their output is redacted.
- `/new` from Telegram no longer launches agents with skip-permissions flags: `claude-yolo` is removed, and `agy` no longer gets `--dangerously-skip-permissions` (the `agy-safe` alias is used); the allowlisted agents are `squad`/`squad-devkit`, `claude`, `agy`, `codex`, `opencode`, and `grok`.
- A PreToolUse guard hook (`scripts/lib/squad-telegram-guard.sh`) is added to every Claude Code manager started while Telegram is configured (not only `/new claude`), appended after the existing plan guard, so it cannot be bypassed by a yolo agent alias or `--dangerously-skip-permissions`; set `TELEGRAM_GUARD=0` to disable only this guard.

### Added
- Worker runs snapshot their plan (`plan_snapshot`, `plan_sha256`), retain reasoning-token counts, and report cost as engine-reported, price-estimated, or unknown; `squad-devkit --stats` adds a Cost column. Per-model prices use `.squad/prices.json` and `templates/devkit/prices.json.example`.
- Worker gate retries (`--loop`, `--gate`, `--expect-file`), DAG plan runs (`--run-plan`), lost-run recovery (`--resume`, `--engine-alive`), and `squad-devkit --eval` scoring.
- `squad-learn` proposes and manages approved path-scoped team notes, with TTY approval and sandbox checks; the Squad Deck adds a Needs you list for runs waiting on the manager.
- The squad deck installs as a user-scope Claude Code plugin (`.claude-plugin/marketplace.json`, `squad-deck@squad-devkit`): `install-devkit.sh` adds the marketplace and the plugin (`--no-deck` skips it), running sessions pick it up with `/reload-plugins`, the launcher then skips `--plugin-dir`, and sessions that are not squad sessions only get `/deck`.
- Squad deck (`mods/squad-deck`): a Claude Code mod, loaded with `--plugin-dir` for the Claude manager (Claude Code 2.1.289+), that docks a live, observe-only dashboard of this session's workers (state, elapsed time, tokens, verify, verdict and live activity from the status files and log tails), permission-check chips, the last Bash commands with secrets redacted, a band above the prompt and a status-line summary. `/deck [open|close|layout auto|compact|wide|mini]`; turn it off with `SQUAD_DEVKIT_DECK=0` or `deck=off` in config; `squad-devkit --doctor` prints `Deck: on|off (<reason>)`.
- Pre-plan read-only `scout` role (`templates/devkit/scout.md`, `--role scout`) for offloading file discovery, symbol search, and codebase exploration to cheap models before writing a plan: exempt from the manager `--plan` requirement when no plan is given, runs without a worktree, enforces engine-level read-only limits (Claude/ccr `Read,Glob,Grep`, Codex `--sandbox read-only`, OpenCode `--agent plan`), defaults to a 10-minute timeout (`SQUAD_WORKER_SCOUT_TIMEOUT`), and auto-picks the cheapest configured/fast engine when `--engine` is omitted (configurable via `squad-devkit --scout ENGINE[:MODEL]`, `SQUAD_WORKER_SCOUT_ENGINE` / `SQUAD_WORKER_SCOUT_MODEL`, or `scout_engine=` / `scout_model=` in config).
- Graph v2 (`w` or `--layout g2`) shows manager dispatch, responsive worker cards, live activity and token totals, with animated links to review.
- Telegram remote (`squad-devkit telegram setup|start|stop|status|run`, `squad-telegram`): one bot controls every running manager from your phone (`/list`, `/to`, plain text, reply-to), with manager replies, worker results and waiting-for-input notices sent back. Only the paired private chat is served, phone text is stripped of control characters, and `SQUAD_DEVKIT_TELEGRAM=0` or a `telegram-exclude` / `TELEGRAM_EXCLUDE` path list keeps client workspaces off Telegram.
- Orchestration cards show live activity, worker health and verification, merge and scope status; plan progress, Flow filters and worker details/actions make runs easier to inspect. Desktop completion notifications can be disabled with `SQUAD_DEVKIT_NOTIFY=0`.
- Plan task briefs, opt-in verification retry escalation and gated automatic merging; run statistics and a doctor split test. Low-risk, low-complexity plans may omit Perspectives.
- In-session `squad-devkit update` and `squad-devkit reload` (`--update`, `--reload`, `restart`): refreshes `.squad/roles/` templates, re-links devkit commands, sends `SIGHUP` to running `squad-orchestration.sh` views, and prints the updated manager instructions to stdout so a running manager session adopts pulled devkit changes or updated config without restarting. `update` fast-forward pulls the devkit checkout first (skipping the pull and exiting `1` after reloading if the checkout has local changes) and re-execs the new script for the reload steps.
- Hierarchy mode (`squad-worker <id> --role sub-manager`, `scripts/squad-submanager.sh`, `templates/devkit/sub-manager.md`, `--parent`, `--budget-tokens`, `--max-children`, `squad-worker --tree [--json]`): delegates complex tasks across multiple independent areas to sub-managers who plan and review child workers running in the sub-manager's worktree. The outer driver runs child workers directly so sandboxed engines without network access can execute children safely, while authority to merge, commit, and push remains strictly with the root manager.
- Orchestration view (`squad-orchestration`, `squad-devkit --view orchestration|panes`, `SQUAD_WORKER_VIEW`, `view=` in config): manager sessions now default to `orchestration`, where the first worker opens a single live orchestration view beside the manager and later workers reuse it. Pass `--view panes`, set `SQUAD_WORKER_VIEW=panes`, or set `view=panes` in `~/.config/squad-devkit/config` to return to one monitor split pane per worker (standalone `squad-worker` runs still default to `panes`). `install-devkit.sh` links `squad-orchestration` into the bin directory, and `squad-devkit --doctor` reports `View: <mode> (<flag|env|config|default>)`.
- Interactive setup wizard (`squad-devkit --setup`, and the first interactive
  `install-devkit.sh` run): detects installed AI CLIs and offers a default
  setup (manager plus every worker in the built-in trust order) or a personal
  custom setup (choose the manager, which workers to enable, and their
  preference order). The saved order becomes the manager's preference order,
  shown as "in the order the human chose".
- High-risk plans now refuse non-strong worker launches unless `--tier-reason`
  records an override; workers track attempt counts and include previous-round
  report and diff context. `--verify` runs an acceptance command and blocks
  `--merge` on failure; printed reports are capped. Manager startup uses a
  compact mapped model catalog and a shorter manager role prompt.
- Structured reviewer verdict: `reviewer` and `security` workers end their report
  with `VERDICT: APPROVED` or `VERDICT: CHANGES_REQUESTED`, recorded as `verdict=`
  in the status file. `squad-worker --merge` no longer counts a reviewer that
  requested changes; runs without a verdict line keep working as before.
- `squad-worker --own PATHS`: files, directories or globs a worker may change.
  Changes elsewhere are recorded as `scope_violation=` and `--merge` refuses them
  unless `--override-review` is given.
- Shared plan context: workers started with `--plan` receive the plan's Goal,
  Findings and Decisions plus an optional `<plan>.context.md` (bounded by
  `SQUAD_WORKER_MAX_CONTEXT_BYTES`, default 16384); `--no-plan-context` skips it.
- Worker model tiers: `squad-worker --model-tier fast|balanced|strong` resolves
  `SQUAD_WORKER_<ENGINE>_MODEL_<TIER>`, saved project selections in
  `.squad/worker-models.json`, and built-in aliases (`haiku`, `sonnet`, `opus`
  for Claude). Only the balanced tier falls back to the generic engine model
  (`SQUAD_WORKER_<ENGINE>_MODEL`); missing tier mappings fail early with no
  silent downgrade.
- Local model catalog and configuration: `squad-worker --models [--engine NAME]`
  inspects local model candidates as JSON without invoking providers or
  inspecting credentials, while `squad config workers` interactively configures
  saved worker model tiers per installed engine.
- Model provenance tracking: worker status records and monitor dashboards track
  `requested_model`, `model_source`, `actual_model`, and `model_tier`. The
  `actual_model` field is only populated from engine-reported JSON evidence
  (Claude, CCR, and AGY structured events) and remains `unknown` otherwise;
  Codex `--profile` is treated as configuration, not a model.
- Herdr desktop and Orca monitor panes: workers open live monitor panes via
  `herdr-app` (resolved from local `HC_TERMINAL_ID` panes) and Orca
  (`SQUAD_DEVKIT_ORCA_TERMINAL` or `ORCA_PANE_KEY`, using `orca-ide` CLI on
  Linux). `squad-devkit --doctor` reports the active Herdr desktop pane mode.
- Required live monitor split for manager workers: workers launched in manager
  context (`--manager` or `SQUAD_MANAGER_ID`) require a confirmed live split
  monitor and fail immediately instead of running hidden. Setting
  `SQUAD_WORKER_PANES=0` is refused in manager context, and Zellij is rejected
  because it cannot confirm a split.
- AGY stream-json lifecycle and model evidence: native AGY workers parse
  structured stream JSON, verifying a single terminal `SUCCESS` event and
  extracting assistant/result model usage evidence.
- Add session-only `--yolo` for Claude, Codex, and AGY managers/workers, with explicit backend/fallback inheritance and sandbox conflict checks.
- AGY workers run inside AGY's sandbox with all commands allowed (headless AGY aborts on any denied command).
- Plan guardrails: `squad-worker --plan FILE` validates a plan
  (`templates/devkit/plan.md.example`) and records it in the status file and
  report; manager context requires it unless `--no-plan "REASON"` or
  `SQUAD_WORKER_REQUIRE_PLAN=0`.
- `squad-worker --clone URL` and `--init` for new repositories; a repository
  without commits runs in place. `.claude/` is excluded from worktrees and patches.
- `squad-worker --merge` refuses high-risk plans and sensitive patches without
  a newer reviewer run; `--override-review "REASON"` records an override.
- Claude manager guard hook: blocks commit/push without a plan approval and
  Edit/Write outside `.squad/` (`SQUAD_DEVKIT_GUARD`, `SQUAD_DEVKIT_GUARD_ALLOW`).
- The installer links `squad-route` and `squad-ask`.
- Approvals accept an absolute repo path (`- push: /abs/path/to/repo`), which
  avoids matching every repo that shares a basename.
- OpenCode workers run in JSON mode: their token usage is recorded and the
  monitor shows their tool calls; the savings label now separates cache reads
  from fresh tokens, e.g. `saved 1.2M tok (+3.4M cache)`.
- Monitor pane layout: `SQUAD_WORKER_MAX_PANES` (default 4) caps the live panes per manager and `SQUAD_WORKER_PANE_MIN_ROWS` (default 8) refuses a split that would leave a pane smaller than that, with the reason printed instead of a dashboard window. The first Herdr monitor keeps 60% of the tab for the manager (`pane split --ratio` is the original pane's share), later monitors stack inside the monitor column only, and Herdr, WezTerm and Kitty panes close themselves when their monitor exits.
- Finished monitor panes close after `SQUAD_WORKER_PANE_LINGER` seconds (default 15; any key closes during the countdown, `0` closes at once, `-1` waits for Enter); `SQUAD_WORKER_PANE_HOLD` is the older name. The status and countdown lines are cut to the pane width, and the default pane width is 80 columns.

### Changed
- The sensitive-patch doc skip is narrowed to `*.md`, `*.mdx` and `*.rst`;
  secret-looking paths and private keys are checked in every file, and both
  sides of a rename are checked.
- The "squad-route is not configured" notice prints once per project.
- The manager role and the `squad-devkit` skill describe the plan, approval,
  follow-up, and manual-ops workflow.
- `squad-worker --manager <id>` (or `SQUAD_MANAGER_ID`) now requires `--plan`
  or `--no-plan "REASON"`; set `SQUAD_WORKER_REQUIRE_PLAN=0` to opt out.
- `squad-worker --merge` now refuses high-risk plans and sensitive (non-doc)
  patches without a newer reviewer run on the same plan, including for solo
  human merges; `--override-review "REASON"` records an override.
- The Claude manager always gets a settings file with the PreToolUse guard,
  unless `SQUAD_DEVKIT_GUARD=0`.

## [1.0.2] - 2026-11-02

### Added
- Optional `ui-ux` and `security` worker roles; the default team stays manager plus dev, and `security` runs read-only without a worktree.

### Changed
- squad-devkit is now licensed under GPL-3.0. Code from the upstream `squad`
  CLI keeps its MIT license, kept in `LICENSES/MIT-squad.txt`.
- README now covers squad-devkit only and adds Linux install steps and an FAQ;
  the upstream `squad` CLI reference moved to `docs/squad-cli.md` (Chinese:
  `docs/squad-cli.zh-CN.md`).
- CONTRIBUTING lists exactly the checks CI runs.
- `squad-worker --diff <id>` prints a worker's worktree changes without merging.

### Added
- A `squad-devkit` skill for Claude Code and Codex (`skills/squad-devkit/`),
  linked by the installer into `~/.claude/skills` and `~/.codex/skills`, so any
  session can delegate work to workers, review, and merge (`--no-skill` skips it).
- `opencode` worker engine (experimental), between codex and grok in the trust order.
- `squad-devkit --doctor` checks the core tools, manager and worker CLIs, and
  monitor pane support.
- `--workers` / `--disable-workers` (or `SQUAD_DEVKIT_WORKERS`,
  `SQUAD_DEVKIT_DISABLE_WORKERS`, `workers=` / `disabled_workers=` in the config)
  choose which worker engines the manager may use.
- Bash and zsh completions in `scripts/completions/`.
- `--sandbox` / `--no-sandbox` (and `SQUAD_WORKER_SANDBOX=0|1`) to toggle engine sandboxing for Codex (`workspace-write` vs `danger-full-access`) and Claude Code workers.

### Fixed
- Workers fall back to a client type that older `squad` builds accept
  (`ccr` → `claude`, `grok`/`agy` → `codex`) when `squad join` rejects
  `--client <engine>`. With the documented Homebrew `squad` 0.7.6, ccr, grok,
  and agy workers otherwise failed to join.
- Worktrees on paths that go through a symlink (such as `/tmp`) now add
  `.squad/` to `.git/info/exclude`, so merging no longer warns about an
  embedded git repository.
- Worker runs with no file changes finalize without Git exit 128.
- Codex MCP filtering handles plugin transports without invalid configuration;
  Claude workers accept optional scoped `SQUAD_WORKER_CLAUDE_ALLOWED_TOOLS` rules.
- Zsh completion suggests worker engines after `--workers` and `--disable-workers`.
- `squad join --client` accepts `grok`, `agy`, and `ccr`; workers now record
  their own engine as `client_type` (previously `codex`/`claude`).
- The stall watchdog also covers engines that print their report on stdout
  (`grok`, `agy`), so a silent run no longer waits for the full timeout.

### Removed
- Upstream planning notes (`docs/superpowers/`) and the Homebrew tap copy
  (`docs/homebrew-tap/`).

## [1.0.1] - 2026-10-28

### Changed
- Worker monitor panes no longer redraw the whole screen every second, which
  made them flicker. The header prints once, events are appended as they
  happen (coloured by kind), and only the status line is rewritten in place.
  A finished run shows a one-line summary, the merge command, and the report,
  then counts down before closing (Enter closes it at once).
- `squad-monitor --all` redraws its table in place with synchronized output
  and a hidden cursor.

### Fixed
- The monitor no longer stops after the task line when the terminal has no
  UTF-8 locale (for example over SSH or in CI).

## [1.0.0] - 2026-10-28

First public release of squad-devkit.

### Added
- `squad-devkit`: starts one manager (Claude Code by default; Codex, Antigravity,
  Gemini, Grok, or OpenCode when chosen) in the current terminal, a new Ghostty
  window, or tmux. From the home directory it uses the general workspace
  `~/.squad-devkit`, so tasks such as log checks and reports need no project.
- Manager role: triage (workstream, risk, complexity, needs-human), planning from
  five perspectives, trust-based worker selection, verification of every report,
  and fix loops until the acceptance criteria pass.
- `squad-worker`: on-demand workers on `claude` (haiku by default, sonnet or opus
  by choice), `codex`, `grok`, `agy`, or `ccr`
  with roles, `--project`, MCP filtering, time limits, stall detection,
  `--list`, and `--stop`.
- Isolated git worktrees: in a git repository each editing worker works on its
  own branch (`squad/<id>`) from a snapshot of the working tree; the manager
  reviews the diff and runs `squad-worker --merge` (three-way, uncommitted) or
  `--discard`.
- `squad-ask`: workers question the manager or each other while they run.
- Monitor panes for each worker in tmux, Herdr, Zellij, WezTerm, Kitty, iTerm2,
  or Ghostty; one dashboard window in other terminals (macOS Terminal.app,
  GNOME Terminal, Konsole, xterm); `squad-monitor --all` for a table of runs.
- Status line: claude-hud's weekly quota plus the squad label (running workers,
  tokens offloaded from Claude); the installer enables the weekly-quota display.
- Fallback: when Claude Code hits its usage or billing limit, a Codex manager
  takes over the session with a handoff of the recent conversation and tasks.
- `squad-route`: optional advisory triage through a typed-decision router.
- Housekeeping: automatic pruning of old worker runs, `--clean`, `--clean-all`.
- Installer, documentation, demo, contribution and security guides, code of
  conduct, issue and pull request templates, CI for the devkit scripts
  (shellcheck and smoke tests on Linux and macOS), and a release workflow for
  `v*` tags.

### Changed
- The upstream squad CLI release workflow now runs on `squad-v*` tags; the
  upstream website and Homebrew formula are no longer part of this repository.

### Fixed
- `cli_test` built `PATH` with `:` on Windows, which hid the fake binaries the
  `squad doctor` test relies on.
