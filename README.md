<h1 align="center">squad-devkit</h1>

<p align="center"><strong>One expensive manager plans and checks. Cheap workers do the typing. Idle agents cost nothing.</strong></p>

<p align="center">
  <a href="https://github.com/bthanhtung/squad-devkit/actions/workflows/ci.yml"><img src="https://github.com/bthanhtung/squad-devkit/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/bthanhtung/squad-devkit/releases"><img src="https://img.shields.io/github/v/release/bthanhtung/squad-devkit?style=flat-square" alt="Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-22c55e?style=flat-square" alt="License: GPL-3.0" /></a>
  <img src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux%20%7C%20Windows-7c3aed?style=flat-square" alt="macOS | Linux | Windows" />
</p>

squad-devkit turns one terminal into an engineering team. You talk to one manager agent.
It plans the work, hands each task to the cheapest worker that can do it, and checks every result
before anything reaches your repository.

- **Fewer tokens.** Workers start only when there is work, so nothing polls while idle.
- **Parallel and safe.** Each editing worker gets its own git worktree and branch.
- **See every worker live.** A deck inside the Claude Code manager shows each worker's state, model, tokens and current step. It opens when a worker runs, and each tab shows only its own workers.
- **Verified before merge.** The manager reads the diff and reruns the checks. Time limits and stall detection report failures back.
- **Steer from your phone.** A Telegram bot reaches every running manager.
- **Your choice of engine.** Claude, Codex, OpenCode and Grok.

<p align="center">
  <img src="./assets/squad-devkit-demo.gif" alt="Three squad workers run in parallel, each in its own git worktree with a live monitor pane; their changes are then merged and the tests pass" width="860" />
</p>

<p align="center"><sub>A real run in tmux: three Claude haiku workers fix a bug, write tests, and update docs in parallel, each in its own git worktree, then everything is merged and the tests pass.</sub></p>

## Quick start

```bash
git clone https://github.com/bthanhtung/squad-devkit.git
squad-devkit/scripts/install-devkit.sh
squad-devkit "your request"
```

Supports macOS, Linux, WSL2, and Windows with Git Bash/MSYS2. Run `./install.sh` from the checkout, or use `pwsh -File install.ps1` on Windows to install native `squad.exe` and the launchers. You need Bash, Git, one manager CLI (such as `claude`), and one worker engine. Make sure `~/.local/bin` is on your `PATH`. Run `squad-devkit --doctor` to check your setup.

## See your squad

- **Squad deck.** A dashboard docks in the Claude Code manager and opens by itself while workers run. Use `/deck open`, `/deck close`, `/deck layout`, or `/deck theme auto|christmas|off`. Set `SQUAD_DEVKIT_DECK=0` to turn it off. See [squad deck](./docs/squad-devkit.md#squad-deck).
- **Orchestration pane.** Switch between the `g` graph and the `w` swarm layout (Graph v2), or press `x` to toggle seasonal Christmas decorations (`SQUAD_THEME=auto` enables them automatically in December and turns them off from January). See [watching workers](./docs/squad-devkit.md#watching-workers).
- **Phone.** Control every running manager and live `herdr` agent from Telegram with auto-reply summaries and quick-action buttons. See [Telegram remote](#telegram-remote) below or the [full guide](./docs/squad-devkit.md#telegram-remote).

## How it works

You talk to one manager. The manager plans and verifies; cheap read-only scouts explore the codebase and workers do the edits, each in its own git worktree.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/diagrams/architecture-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="./assets/diagrams/architecture-light.svg" />
    <img src="./assets/diagrams/architecture-light.svg" alt="squad-devkit system architecture: Control Plane (Launcher, Manager Agent, Plan Store, Squad Deck) coordinating Isolated Workers (dev-1, dev-2, reviewer) via the Rust SQLite squad bus before verified merge to Git" width="920" />
  </picture>
</p>

A request moves through these steps:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/diagrams/request-flow-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="./assets/diagrams/request-flow-light.svg" />
    <img src="./assets/diagrams/request-flow-light.svg" alt="squad-devkit request lifecycle sequence diagram: Plan & Dispatch, Execute & Report, Verify & Merge, and Guard-checked Approve & Push" width="920" />
  </picture>
</p>

### Hierarchy Mode walkthrough

For larger features spanning multiple domains (e.g. `src/api/` and `src/web/`), Hierarchy Mode lets the Root Manager delegate to scoped Sub-Managers (`depth <= 2`, token-capped), each running parallel workers in its own git worktree before Root Manager verifies and merges:

<p align="center">
  <img src="./assets/demo/squad-devkit-hierarchy-intro.gif" alt="Animated walkthrough of squad-devkit Hierarchy Mode showing Root Manager, parallel Sub-Managers with 600k token caps, isolated git worktrees, Rust SQLite bus, Squad Deck, Telegram remote, and Guard Hook approval" width="920" />
</p>

| Part | What it does |
|---|---|
| `squad-devkit` | Picks the manager CLI and the workspace, then starts the manager with its role prompt (`templates/devkit/manager-devkit.md`). |
| Manager | Triages, plans from five perspectives, briefs workers, verifies every result, and reports to you. It never edits project files: a guard hook blocks edits outside `.squad/` and blocks commit or push without your approval. |
| `squad-worker` | Validates the plan, creates the worktree, starts an engine adapter (`scripts/lib/engines/`: claude, codex, opencode, grok, agy), enforces time limits and file ownership, and merges on request. |
| `squad` | A small Rust binary that serves as the message bus and task store (`.squad/messages.db`). Workers report, ask and answer through it. |
| Orchestration pane | Live view of every worker's status and its conversation with the manager. It closes itself when the work is done. |

## Workers

| Engine | Trust | Use for |
|---|---|---|
| `claude` | highest | Work that must be right the first time; `haiku` by default, `sonnet` for complex or high-risk work, `opus` for the hardest |
| `codex` | high | Normal implementation, debugging, and tests; the only engine with MCP access |
| `opencode`, `grok`, `agy` | medium | Low-risk implementation or a second opinion (experimental) |

The manager runs workers for you. You can also run them yourself:

```bash
squad-worker dev-1 --engine codex --role dev --brief-file brief.md
squad-worker --list                 # running workers and unmerged worktrees
squad-worker --merge dev-1          # apply dev-1's worktree changes (uncommitted)
squad-worker --stop dev-1           # or --stop all
```

## Telegram remote

Control every running squad-devkit manager (in `tmux` or `herdr`) and any live agent running in `herdr` right from your phone, with automatic turn-end reply summaries and quick-action buttons (`▶ Tiếp tục`, `📄 Đọc thêm`, `⏹ Dừng (Esc)`, `✓ Yes` / `✗ No`).

### Setup (5 steps)

1. In Telegram, message `@BotFather`, send `/newbot`, and copy your **bot token**.
2. Pair your laptop (token input is hidden):
   ```bash
   squad-devkit telegram setup
   ```
3. Send the **6-digit pairing code** printed by the terminal to your bot in a private chat (only that private chat is allowed; pairing expires in 5 minutes).
4. Start the daemon and check connected managers/agents:
   ```bash
   squad-devkit telegram start
   squad-devkit telegram status   # stop anytime with: squad-devkit telegram stop
   ```

   Optional lines for `~/.config/squad-devkit/telegram.env`:

   ```
   TELEGRAM_PUSH_CONTENT=0   # default: push only a short notice
   TELEGRAM_NOTIFY_WAITING=1 # 0: no waiting pushes from manager hooks, permission prompts included
   TELEGRAM_NOTIFY_REPLY=all # telegram: push a finished turn only when you sent it from Telegram
   TELEGRAM_REDACT=1         # 0: send text without masking secrets/emails/phones (personal machine only)
   TELEGRAM_GUARD=1          # default: block dangerous tool calls
   ```

   Protect the Telegram account: two-step verification, passcode lock, log out unknown devices.
5. Start managers inside `herdr` or `tmux` (`squad-devkit --tmux /path/to/repo`), or keep using your existing `herdr` panes — they are discovered automatically. Once paired, opening `squad-devkit` (e.g. after a reboot) also auto-starts the Telegram daemon in the background if it is not running (opt out with `SQUAD_DEVKIT_TELEGRAM_AUTOSTART=0`).

### Phone commands

- `/list` — list all running managers and live `herdr` agents with their tab/pane names, numbers (`1`, `2`, …), and latest context (`title` or recent prompt).
- `/new [agent] [project|-] [name]` — open a new `herdr` tab with an allowlisted agent (`squad`/`squad-devkit` default, `claude`, `agy`, `codex`, `opencode`, `grok`), auto-resolving project repos and respecting `telegram-exclude`. `claude` starts with the Telegram guard (see [Security](#security)).
- `/close <n|name>` — close a tab/pane with an inline confirmation button (pass `-f` to skip confirmation).
- `/<n|name> [text]` — shortcut for `/to`: switch to a tab/number (e.g. `/8` or `/myapp`) or send text directly (e.g. `/myapp check logs`, `/web_app status`).
- `/to <n|name> <text>` — explicit send (useful if a tab shares a built-in command name).
- `/name <n|name> <new-name>` (or `/rename`) — give any pane an easy short name (syncs with `herdr pane rename`; pass `-` to clear).
- Plain text (or replying to any bot message) — sends directly to the current/replied target; bare `y`/`n`/`1`–`9` answers permission prompts directly.
- `/summary [n|name]` (or `/sum`) — concise summary of the latest result on screen (default button **📝 Tóm tắt** on bot messages); only for panes started by squad-devkit, and output is redacted.
- `/read [n|name]` — capture the full latest 35 lines from a pane's screen when you want more detail; only for panes started by squad-devkit, and output is redacted.
- `/key [n|name] <Enter|Esc|C-c|Tab|Up|Down|Space>` — send an allowlisted control key.
- Inline buttons under replies let you tap **Continue**, **Read more**, **Esc**, **Yes/No**, or **/list** without typing.
- Exclude sensitive workspaces with `SQUAD_DEVKIT_TELEGRAM=0` or `~/.local/state/squad-devkit/telegram-exclude` (disable non-squad `herdr` discovery with `SQUAD_TELEGRAM_HERDR_DISCOVER=0`). See [Telegram remote](./docs/squad-devkit.md#telegram-remote) for security details.

## Learn more

- [Full guide](./docs/squad-devkit.md): [highlights](./docs/squad-devkit.md#highlights), [configuration](./docs/squad-devkit.md#configuration-reference), [model selection](./docs/squad-devkit.md#worker-model-selection), [hierarchy mode](./docs/squad-devkit.md#hierarchy-mode), [watching workers](./docs/squad-devkit.md#watching-workers), [YOLO sessions](./docs/squad-devkit.md#opt-in-yolo-sessions), [project status](./docs/squad-devkit.md#project-status), [FAQ](./docs/squad-devkit.md#faq)
- [Telegram remote](./docs/squad-devkit.md#telegram-remote): control every running manager from your phone
- [Squad deck](./docs/squad-devkit.md#squad-deck): a live, observe-only worker dashboard docked in the Claude Code manager
- [squad CLI reference](./docs/squad-cli.md)
- [Changelog](./CHANGELOG.md)
- Demos: [setup wizard](./assets/demo/setup-wizard.gif), [orchestration view](./assets/demo/orchestration-graph.gif), [hierarchy mode](./assets/demo/hierarchy.gif), [hierarchy walkthrough](./assets/demo/squad-devkit-hierarchy-intro.gif), [classic panes](./assets/demo/panes.gif)

## Security

Codex workers run sandboxed to the project. Claude workers run shell commands only inside Claude Code's sandbox. squad-devkit never stores credentials.

Outbound Telegram text is redacted and only short notices are pushed by default; every Claude Code manager gets a Telegram guard hook while Telegram is configured, next to the plan guard. Details in [Telegram remote → Security](./docs/squad-devkit.md#telegram-security).

See [SECURITY.md](./SECURITY.md) to report a vulnerability.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](./CONTRIBUTING.md) for the setup and the checks CI runs.

## Credits

Built by [TungDaDev](https://github.com/bthanhtung) on [squad](https://github.com/mco-org/squad) by mco-org, which provides the SQLite message bus and the `squad` CLI.

## License

Released under the [GNU General Public License v3.0](./LICENSE). Code from the upstream squad CLI keeps its MIT license in [LICENSES/MIT-squad.txt](./LICENSES/MIT-squad.txt).
