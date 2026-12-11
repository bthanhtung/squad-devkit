#!/usr/bin/env bash
# --merge <id> uses the status of the run that owns the worktree, not the newest run with that id:
# a newer same-id run in another repository must not supply the --own scope or the repository.
# A stub engine stands in for every real one; nothing touches the network.
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID ORCA_PANE_KEY SQUAD_DEVKIT_ORCA_TERMINAL
export SQUAD_DEVKIT_NOTIFY=0
unset HC_TERMINAL_ID SQUAD_DEVKIT_WORKSPACE SQUAD_WORKTREE_WORKSPACE SQUAD_MANAGER_ID SQUAD_DEVKIT_YOLO \
  SQUAD_WORKER_REQUIRE_PLAN
unset TMUX TMUX_PANE SQUAD_DEVKIT_GHOSTTY_TERMINAL HERDR_PANE_ID HERDR_ENV HERDR_SOCKET_PATH \
  WEZTERM_PANE KITTY_WINDOW_ID ITERM_SESSION_ID ZELLIJ ZELLIJ_SESSION_NAME DISPLAY WAYLAND_DISPLAY
export TERM_PROGRAM=test-terminal
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}: $*" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/squad-worker-same-id.XXXXXX")" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$tmp/bin"

# --- engine stub and workspace --------------------------------------------------
cat >"$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
# Stand-in engine: optionally edits files (FAKE_EDIT=path=content, one per line), then reports on stdout.
while IFS= read -r edit; do
  [[ -n "$edit" ]] || continue
  mkdir -p "$(dirname "${edit%%=*}")"
  printf '%s\n' "${edit#*=}" >"${edit%%=*}"
done <<<"${FAKE_EDIT:-}"
echo 'Done. Files: none. Verification: ok.'
EOF
chmod +x "$tmp/bin/grok"
cat >"$tmp/bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORKER_HERDR_LOG"
if [[ "$1 $2" == 'pane split' ]]; then
  printf '{"result":{"pane":{"pane_id":"w1:p%s","focused":false}}}\n' "$(grep -c '^pane split' "$WORKER_HERDR_LOG")"
elif [[ "$1 $2" == 'pane run' ]]; then
  # Do not run the pane command: it ends by closing its pane with `herdr`, and a
  # background job outliving this test would resolve that against a real herdr.
  :
fi
EOF
chmod +x "$tmp/bin/herdr"
export PATH="$repo_root/target/debug:$tmp/bin:$PATH"
export WORKER_HERDR_LOG="$tmp/herdr"
# Pin the classic view: the fake herdr only records the pane calls.
export HERDR_ENV=1 HERDR_PANE_ID=w1:pM SQUAD_WORKER_PANE_HOLD=0 SQUAD_WORKER_VIEW=panes
worker="$repo_root/scripts/squad-worker.sh"
git_q() { git -c user.name=t -c user.email=t@t "$@"; }

mkdir "$tmp/ws"
cd "$tmp/ws"
squad init >/dev/null
cp "$repo_root/templates/devkit/dev.md" .squad/roles/dev.md
squad join manager --role manager-devkit --client claude --protocol-version 2 >/dev/null

# expect_exit STATUS PATTERN CMD...
expect_exit() {
  local want="$1" pattern="$2" status=0
  shift 2
  "$@" >"$tmp/out" 2>&1 </dev/null || status=$?
  [[ "$status" == "$want" ]] || { cat "$tmp/out" >&2; fail "$* exited $status, want $want"; }
  grep -q -- "$pattern" "$tmp/out" || { cat "$tmp/out" >&2; fail "$*: missing '$pattern'"; }
}

make_repo() { # make_repo DIR
  git_q init -q -b main "$1"
  echo base >"$1/a.txt"
  echo base >"$1/b.txt"
  git -C "$1" add -A
  git_q -C "$1" commit -qm init
}
repo_a="$tmp/repo-a"
repo_b="$tmp/repo-b"
make_repo "$repo_a"
make_repo "$repo_b"

# run_a EDIT: a dev-1 run in repo A with a real worktree that owns only a.txt.
run_a() {
  FAKE_EDIT="$1" "$worker" dev-1 --engine grok --worktree --project "$repo_a" --no-plan test --own a.txt \
    --brief 'Edit' >/dev/null
}

# newer_b_status: a newer dev-1 status for repo B, owning b.txt, whose worktree no longer exists.
newer_b_status() {
  local file=".squad/workers/dev-1-29991231-235959.status"
  rm -f "$file"
  printf 'worker=dev-1\nrole=dev\nstate=completed\nrepository=%s\nworktree=%s\nowned=b.txt\nverify=pass\n' \
    "$repo_b" "$tmp/repo-b-worktrees/dev-1" >"$file"
  touch -t 209912312359 "$file"
}

# 1. --project A: A's own run supplies owned=a.txt, so the merge goes through.
run_a "a.txt=from-a-1"
newer_b_status
expect_exit 0 'Merged dev-1' "$worker" --merge dev-1 --project "$repo_a"
! grep -q 'outside its --own scope' "$tmp/out" || fail "--project merge used repo B's scope"
! grep -q 'scope check skipped' "$tmp/out" || fail "--project merge did not find A's run"
[[ "$(cat "$repo_a/a.txt")" == from-a-1 ]] || fail "--project merge did not apply"
git -C "$repo_a" checkout -q -- a.txt

# 2. No --project: the newest run whose worktree still exists (A's) picks the repository.
run_a "a.txt=from-a-2"
newer_b_status
expect_exit 0 'Merged dev-1' "$worker" --merge dev-1
! grep -q 'outside its --own scope' "$tmp/out" || fail "merge without --project used repo B's scope"
[[ "$(cat "$repo_a/a.txt")" == from-a-2 ]] || fail "merge without --project did not apply"
[[ "$(cat "$repo_b/a.txt")" == base ]] || fail "merge without --project touched repo B"
git -C "$repo_a" checkout -q -- a.txt

# 3. A's run editing outside its own scope is still blocked, newer repo B run or not.
run_a $'a.txt=from-a-3\nb.txt=stray'
newer_b_status
expect_exit 3 'outside its --own scope: b.txt' "$worker" --merge dev-1
[[ "$(cat "$repo_a/b.txt")" == base ]] || fail "blocked merge changed repo A"
expect_exit 3 'outside its --own scope: b.txt' "$worker" --merge dev-1 --project "$repo_a"
"$worker" --discard dev-1 --project "$repo_a" >/dev/null

echo "squad_worker_merge_same_id_smoke: ok"
