# Proposal for a local agent orchestration CLI

**Status — proposed for review.** The commands below describe a future interface.
This proposal adds no executable or database changes.

The first release should let an operator start two independent tasks, detach
from the terminal, answer a worker's question after reconnecting, and retry
one failed task while preserving the other task's work. Each result should
lead to the exact diff and verification evidence for that attempt.

## Entry point and scope

Use a separate `squad-ctl` entry point. The existing `squad-devkit` launcher
accepts project names, including directories named after commands. A separate
entry point keeps those calls unambiguous. The installer must detect an
existing executable with that name before creating a link.

Start with one host and tmux. Reuse the [Squad CLI](squad-cli.md) for tasks,
messages and run records, and the [Devkit](squad-devkit.md) for scheduling,
monitors, worktrees and integration checks. Keep existing command syntax,
output and exit codes stable. The initial release needs no new daemon.

## Example workflow

Assume a validated plan with two independent tasks and disjoint file ownership.
The IDs below stand for values returned by the CLI. One request can create
multiple runs. Each retry receives a new run ID linked to its predecessor.

```sh
squad-ctl start --plan demo --jobs 2 --request-id demo-01 --json
squad-ctl ls --json
squad-ctl watch r1
squad-ctl detach s1
squad-ctl attach s1
squad-ctl inbox ls --json
squad-ctl inbox reply m1 --run r2 --file answer.md
squad-ctl wait r1 r2 --all --timeout 900
squad-ctl diff r1
# If r2 failed, retry only that attempt.
squad-ctl retry r2 --request-id demo-02
```

Return the session ID, request ID and created run IDs from `start`. Provide
versioned JSON for queries, keep diagnostics on stderr and document exit codes
before implementation. A timeout or Ctrl+C ends the wait or watch. Workers
keep running.

## Lifecycle guarantees

### Concurrent starts

Reserve each request atomically in SQLite before joining the team or launching
a worker. Scope the key to the workspace and fingerprint the plan contents
and execution arguments. Repeating an identical request returns the existing
group of runs. Reusing a key with different inputs returns a conflict.

Guard active tasks across both single-task and scheduled launches, even when
clients use different request IDs. Reject a duplicate managed worker identity
instead of silently allocating a suffixed name. After a crash between reservation
and status recording, reconcile with the launcher before permitting a retry.
If ownership is uncertain, report the uncertainty and preserve the worktree.

### Sessions and questions

Run the manager and scheduler inside tmux. Attach only to a live manager or
monitor pane after checking its owner. Detaching leaves the session running.
Report a dead manager explicitly. Recovery of a lost run must retain the
existing ownership checks.

Track unanswered questions independently of mailbox read receipts. Key each
question by workspace, run and message ID. Listing questions must leave the
manager's queue intact. The manager forwards a reply once to the intended
worker. Reject duplicate, expired and wrong-run replies. A mandatory approval
that times out leaves the dependent step blocked with a visible reason.

### Evidence and integration

Keep process liveness, run outcome and integration status separate. Include
partial runs in summaries, handoffs and cost totals. Never carry a previous
merge forward to a new attempt by the same worker. Mark ambiguous historical
records as unresolved.

Show staged and unstaged changes and list untracked files without changing
HEAD, the index or worktree contents. Label a running worker's diff as
provisional. Bind verification and review to the workspace, run, worktree,
base revision and SHA-256 digest of the complete in-scope patch, including
new files. Invalidate evidence when the base or patch changes.

Before stopping a process, check the host, owner, process identity and start
time under the same lock as the action. Keep stop and merge preview-only
until their identity and permission checks are enforceable. Preserve all
existing review gates. Never discard unpreserved work during cleanup.

## Delivery and acceptance

| Stage | Deliverable | Required test |
| --- | --- | --- |
| 1 | CLI contract, help, completions and fixtures | Existing projects named `plan`, `agent` or `run` still open. Invalid control commands launch nothing. |
| 2 | Run listing, evidence and read-only diff | Reuse a worker ID after merge. The next run awaits review. Compare HEAD, index and files before and after diff. |
| 3 | Parallel launch with isolated worktrees and monitors | Race two clients, vary request keys and inputs, then interrupt launch before status recording. No task gains a second live worker. |
| 4 | Detach, attach, inbox, wait, retry and guarded stop | Detach for over five minutes, test a pending approval, a dead pane and a reused PID. Retry only the failed task. |
| 5 | Verify and guarded merge | Reject partial runs, stale patches, changed bases and reviews from another run. Retain work after conflicts. |
| 6 | Orca and Herdr integrations | Repeat the workflow per backend. Distinguish live tests, simulated coverage and unsupported operations. |

Stages 1–4 form the **tmux preview**. Stage 5 gates integration through the
new CLI. Ship each backend only after testing the capabilities it advertises.
Defer remote control, automatic model selection and a new dashboard.

One regression fixture should record a completed run costing $1, its merge,
a second completed run by the same worker costing $2, and a partial run by
another worker costing $3. Expect three runs, $6 in recorded cost, the second
run awaiting review, and the partial run visible in the handoff.

## Verification and rollback

Exercise the workflow with fake engines in a disposable repository before
using live agents. Add concurrency and crash tests alongside existing suites.

```sh
cargo test --all
bash tests/squad_completions_smoke.sh
bash tests/squad_devkit_launcher_smoke.sh
bash tests/squad_plan_bundle_smoke.sh
bash tests/squad_worker_plan_bundle_smoke.sh
bash tests/squad_worker_plan_smoke.sh
bash tests/squad_worker_recovery_smoke.sh
```

Require a migration and rollback test before changing persistent storage.
Disabling the new entry point must leave existing runs, evidence and worktrees
accessible through the current tools.
