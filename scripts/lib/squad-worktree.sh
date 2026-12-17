#!/usr/bin/env bash
# Isolated git worktrees for squad workers. Each worker gets its own worktree
# and branch (squad/<worker-id>) under the squad workspace,
# .squad/worktrees/<repository>-<hash>/<worker-id>, which `git status` ignores
# through .git/info/exclude. (Not inside .git: agents treat files there as
# sensitive and refuse to edit them.) A worktree starts from a snapshot of the
# repository's working tree (tracked and untracked files, minus ignored ones)
# taken without touching the real index, and its changes come back as a patch
# applied with a three-way merge.

worktree_repository_root() {
  git -C "$1" rev-parse --show-toplevel 2>/dev/null
}

# Worktree directory for a repository: worktree_home <repository-root>.
# SQUAD_WORKTREE_WORKSPACE (the squad workspace) must be set.
worktree_home() {
  local root="$1" hash
  hash="$(printf '%s' "$root" | cksum | cut -d ' ' -f 1)"
  printf '%s/.squad/worktrees/%s-%s\n' "${SQUAD_WORKTREE_WORKSPACE:?}" "$(basename "$root")" "$hash"
}

# Keeps .squad/ out of `git status` when the worktrees live inside the repository.
worktree_exclude_squad() {
  local root="$1" exclude workspace physical_root
  # Compare physical paths: git reports them resolved (/private/tmp, not /tmp).
  workspace="$(cd "${SQUAD_WORKTREE_WORKSPACE:?}" && pwd -P)" || return 0
  physical_root="$(cd "$root" && pwd -P)" || return 0
  case "$workspace/" in
    "$physical_root"/*) ;;
    *) return 0 ;;
  esac
  exclude="$(git -C "$root" rev-parse --path-format=absolute --git-path info/exclude)" || return 0
  mkdir -p "$(dirname "$exclude")"
  grep -qxE '/?\.squad/?' "$exclude" 2>/dev/null || printf '.squad/\n' >>"$exclude"
}

# Keeps .claude/ out of `git status` for a directory inside a git repository, through
# the shared info/exclude (never the tracked .gitignore): worktree_exclude_claude <dir>.
worktree_exclude_claude() {
  local exclude top
  git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || return 0
  # --path-format needs git 2.31; older git prints a path relative to the top level.
  if ! exclude="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || top=""
    exclude="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || exclude=""
    if [[ -n "$exclude" && "$exclude" != /* ]]; then
      # Relative output is relative to the directory git ran in, which is $1.
      exclude="$(cd "$1" && cd "$exclude" 2>/dev/null && pwd)" || exclude="${top:+$top/}$exclude"
    fi
  fi
  exclude="$exclude/info/exclude"
  if [[ "$exclude" == /info/exclude ]] || ! { mkdir -p "$(dirname "$exclude")" &&
    { grep -qxE '/?\.claude/?' "$exclude" 2>/dev/null || printf '.claude/\n' >>"$exclude"; }; } 2>/dev/null; then
    echo "squad-worker: could not exclude .claude/ from git status ($exclude not writable)." >&2
  fi
  return 0
}

# Prints a commit holding the repository's current working tree.
worktree_snapshot() {
  local root="$1" index tree
  local parent=()
  index="$(mktemp)"
  rm -f "$index"
  if git -C "$root" rev-parse -q --verify HEAD >/dev/null; then
    GIT_INDEX_FILE="$index" git -C "$root" read-tree HEAD
    parent=(-p HEAD)
  fi
  GIT_INDEX_FILE="$index" git -C "$root" add -A
  tree="$(GIT_INDEX_FILE="$index" git -C "$root" write-tree)"
  rm -f "$index"
  git -C "$root" -c user.name=squad-devkit -c user.email=squad-devkit@localhost \
    commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "squad-devkit snapshot"
}

# Serialise worktree snapshot/creation/apply per repository with ownership checks and stale recovery.
worktree_lock() {
  local home="$1" lock="$1/.lock" host owner_pid owner_host actual
  host="$(hostname -s 2>/dev/null || uname -n)"
  mkdir -p "$home"
  for _ in $(seq 1 60); do
    if mkdir "$lock" 2>/dev/null; then
      if printf 'pid=%s\nhost=%s\n' "$$" "$host" >"$lock/owner.tmp.$$" 2>/dev/null && mv "$lock/owner.tmp.$$" "$lock/owner" 2>/dev/null; then
        return 0
      fi
      rm -f "$lock/owner.tmp.$$" 2>/dev/null || true
      rmdir "$lock" 2>/dev/null || true
      return 1
    fi
    if [[ -f "$lock/owner" ]]; then
      owner_pid="$(sed -n 's/^pid=//p' "$lock/owner" 2>/dev/null | tail -n 1)"
      owner_host="$(sed -n 's/^host=//p' "$lock/owner" 2>/dev/null | tail -n 1)"
      if [[ "$owner_host" == "$host" && "$owner_pid" =~ ^[1-9][0-9]*$ ]] &&
         actual="$(LC_ALL=C ps -axo pid= 2>/dev/null)" &&
         ! awk -v pid="$owner_pid" '$1 == pid { found=1 } END { exit !found }' <<<"$actual"; then
        if mkdir "$lock/reclaim" 2>/dev/null; then
          if [[ "$(sed -n 's/^pid=//p' "$lock/owner" 2>/dev/null | tail -n 1)" == "$owner_pid" &&
                "$(sed -n 's/^host=//p' "$lock/owner" 2>/dev/null | tail -n 1)" == "$owner_host" ]] &&
             [[ ! -e "$lock.stale.$$" ]] && mv "$lock" "$lock.stale.$$" 2>/dev/null; then
            rm -f "$lock.stale.$$/owner"
            rmdir "$lock.stale.$$/reclaim" "$lock.stale.$$" 2>/dev/null || true
            continue
          fi
          rmdir "$lock/reclaim" 2>/dev/null || true
        fi
      fi
    fi
    sleep 0.25
  done
  echo "squad-worktree: timed out waiting for worktree lock in $home" >&2
  return 1
}

worktree_unlock() {
  local home="$1" lock="$1/.lock" host owner_pid owner_host
  [[ -d "$lock" ]] || return 0
  host="$(hostname -s 2>/dev/null || uname -n)"
  if [[ -f "$lock/owner" ]]; then
    owner_pid="$(sed -n 's/^pid=//p' "$lock/owner" 2>/dev/null | tail -n 1)"
    owner_host="$(sed -n 's/^host=//p' "$lock/owner" 2>/dev/null | tail -n 1)"
  fi
  if [[ -n "${owner_pid:-}" && "$owner_pid" == "$$" && -n "${owner_host:-}" && "$owner_host" == "$host" ]]; then
    rm -f "$lock/owner"
    rmdir "$lock" 2>/dev/null || true
  fi
}

# Prints the worker's worktree path, creating it from a fresh snapshot unless an
# unmerged one already exists (fix rounds continue in the same worktree).
worktree_create() {
  local root="$1" id="$2" home path base
  home="$(worktree_home "$root")" || return 1
  path="$home/$id"
  mkdir -p "$home"
  worktree_exclude_squad "$root"
  if [[ -d "$path" && -f "$home/$id.base" ]]; then
    printf '%s\n' "$path"
    return 0
  fi
  worktree_lock "$home" || return 1
  base="$(worktree_snapshot "$root")" &&
    git -C "$root" worktree add -q -f -B "squad/$id" "$path" "$base" >/dev/null 2>&1 &&
    printf '%s\n' "$base" >"$home/$id.base"
  local status=$?
  worktree_unlock "$home"
  (( status == 0 )) || return "$status"
  printf '%s\n' "$path"
}

worktree_base() {
  local home
  home="$(worktree_home "$1")" || return 1
  cat "$home/$2.base" 2>/dev/null
}

# Commits whatever the worker left in its worktree to its branch.
worktree_commit() {
  local path="$1" message="$2"
  git -C "$path" add -A
  if ! git -C "$path" diff --cached --quiet; then
    git -C "$path" -c user.name=squad-devkit -c user.email=squad-devkit@localhost \
      commit -q --no-verify -m "$message"
  fi
}

# Prints the worker's changes since its snapshot as a binary-safe patch.
worktree_patch() {
  local root="$1" id="$2" home base
  home="$(worktree_home "$root")" || return 1
  base="$(worktree_base "$root" "$id")" || return 1
  # Agent settings under .claude/ are never part of a worker's deliverable.
  git -C "$home/$id" diff --binary --no-renames "$base" HEAD -- . ':(exclude).claude' ':(exclude,glob)**/.claude/**'
}

# Applies a patch to the repository's working tree with a three-way merge.
# A temporary index built from the working tree stands in for the real one,
# which stays untouched; conflicts leave standard markers in the files.
worktree_apply() {
  local root="$1" patch="$2" index home="" status=0
  if [[ -n "${SQUAD_WORKTREE_WORKSPACE:-}" ]]; then
    home="$(worktree_home "$root")" || return 1
    worktree_lock "$home" || return 75
  fi
  index="$(mktemp)"
  rm -f "$index"
  if git -C "$root" rev-parse -q --verify HEAD >/dev/null; then
    GIT_INDEX_FILE="$index" git -C "$root" read-tree HEAD
  fi
  GIT_INDEX_FILE="$index" git -C "$root" add -A
  GIT_INDEX_FILE="$index" git -C "$root" apply --3way "$patch" 2>&1 || status=$?
  rm -f "$index"
  [[ -z "$home" ]] || worktree_unlock "$home"
  return "$status"
}

worktree_remove() {
  local root="$1" id="$2" home
  home="$(worktree_home "$root")" || return 1
  git -C "$root" worktree remove --force "$home/$id" >/dev/null 2>&1 || rm -rf "${home:?}/$id"
  git -C "$root" worktree prune >/dev/null 2>&1 || true
  git -C "$root" branch -D -q "squad/$id" >/dev/null 2>&1 || true
  rm -f "$home/$id.base"
}
