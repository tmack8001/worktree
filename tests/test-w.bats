#!/usr/bin/env bats
# Test suite for w.sh (POSIX sh variant)
# Run: bats tests/test-w.bats
#      make test

setup_file() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd -P)"
  export REPO_ROOT
  # Hermetic git: a fixed, obviously fake identity and no system or global
  # config (CI runners have no user.name/user.email; a developer's signing,
  # hooks or defaults must not change the results).
  export GIT_AUTHOR_NAME="worktree test" GIT_AUTHOR_EMAIL="test@example.invalid"
  export GIT_COMMITTER_NAME="worktree test" GIT_COMMITTER_EMAIL="test@example.invalid"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG GIT_CONFIG_SYSTEM
  # The real tmux (if any), captured before a test puts a fake one on PATH,
  # so teardown can always stop the test's private tmux server.
  # WORKTREE_TEST_TMUX=<path> (make test-tmux TMUX_BIN=...) puts that tmux
  # first on PATH as `tmux`, for w.sh and for the tests alike.
  if [ -n "${WORKTREE_TEST_TMUX:-}" ]; then
    mkdir -p "$BATS_FILE_TMPDIR/tmux-bin"
    ln -sf "$WORKTREE_TEST_TMUX" "$BATS_FILE_TMPDIR/tmux-bin/tmux"
    PATH="$BATS_FILE_TMPDIR/tmux-bin:$PATH"
    export PATH
  fi
  REAL_TMUX="$(command -v tmux 2>/dev/null || true)"
  export REAL_TMUX
}

setup() {
  # Source in setup so every test subprocess has the functions available; with
  # TEST_SH set they run under that shell (tests/shell-under-test.bash).
  load shell-under-test
  w_source "$REPO_ROOT/w.sh"

  TEST_DIR="$(mktemp -d)"
  # Resolve symlinks (macOS /tmp -> /private/tmp) so path comparisons work
  TEST_DIR="$(cd "$TEST_DIR" && pwd -P)"
  export TEST_DIR

  git init --bare "$TEST_DIR/remote.git" -q
  # main whatever init.defaultBranch says (unset on CI: master), so later
  # clones of the remote check out main
  git -C "$TEST_DIR/remote.git" symbolic-ref HEAD refs/heads/main
  git clone       "$TEST_DIR/remote.git" "$TEST_DIR/repo" -q
  git -C "$TEST_DIR/repo" checkout -b main -q
  echo "init"   > "$TEST_DIR/repo/README.md"
  git -C "$TEST_DIR/repo" add README.md
  git -C "$TEST_DIR/repo" commit -qm "initial commit"
  git -C "$TEST_DIR/repo" push -u origin main -q
  git -C "$TEST_DIR/repo" remote set-head origin main

  export REPO="$TEST_DIR/repo"
  export WTS="$TEST_DIR/repo-worktrees"

  # Any tmux a test reaches talks to a private server under TEST_DIR, never
  # the user's (TMUX_TMPDIR picks the socket dir; TMUX would point at the
  # current server, so drop it).
  mkdir -p "$TEST_DIR/tmux"
  export TMUX_TMPDIR="$TEST_DIR/tmux"
  unset TMUX
}

teardown() {
  # Stop whatever a test left running in the background (also when it failed
  # half-way): an orphan holding one of bats' fds keeps bats waiting forever.
  _bg_stop
  # Stop the private tmux server, if a test started one: a detached server
  # inherits bats' output pipe and would keep bats waiting forever.
  if [ -n "$REAL_TMUX" ]; then
    TMUX_TMPDIR="$TEST_DIR/tmux" "$REAL_TMUX" kill-server >/dev/null 2>&1 || true
  fi
  cd "$BATS_TEST_DIRNAME" || return
  rm -rf "$TEST_DIR"
}

# A PATH directory with only the commands w.sh needs, so `command -v tmux`
# (and fzf) fail even where they are installed next to git.
_path_without_tmux() {
  local bin="$TEST_DIR/no-tmux-bin" c p
  mkdir -p "$bin"
  for c in git mktemp basename dirname cat rm sort awk grep sed tr head cut wc mkdir find cp mv; do
    p="$(command -v "$c")" || continue
    ln -sf "$p" "$bin/$c"
  done
  printf '%s' "$bin"
}

# Output with ANSI colour sequences removed.
_plain() {
  printf '%s' "$1" | sed "s/$(printf '\033')\[[0-9;]*m//g"
}

# ── _w_repo_info ───────────────────────────────────────────────────

@test "_w_repo_info: resolves main repo from repo root" {
  cd "$REPO"
  _w_repo_info
  [ "$W_MAIN_REPO" = "$(pwd -P)" ]
}

@test "_w_repo_info: sets worktrees dir" {
  cd "$REPO"
  _w_repo_info
  [ "$W_WORKTREES_DIR" = "$TEST_DIR/repo-worktrees" ]
}

@test "_w_repo_info: resolves main repo from inside a worktree" {
  git -C "$REPO" worktree add "$WTS/probe" -b probe -q
  cd "$WTS/probe"
  _w_repo_info
  [ "$W_MAIN_REPO" = "$(cd "$REPO" && pwd -P)" ]
}

# ── _w_base_branch ─────────────────────────────────────────────────

@test "_w_base_branch: reads base_branch from .worktree.toml" {
  echo 'base_branch = "develop"' > "$REPO/.worktree.toml"
  result=$(_w_base_branch "$REPO")
  [ "$result" = "develop" ]
}

@test "_w_base_branch: falls back to origin HEAD" {
  result=$(_w_base_branch "$REPO")
  [ "$result" = "main" ]
}

@test "_w_base_branch: toml without base_branch falls back to origin HEAD" {
  printf '[profile.default]\nbranches = "*"\n' > "$REPO/.worktree.toml"
  result=$(_w_base_branch "$REPO")
  [ "$result" = "main" ]
}

# ── _w_repo_name_from_url ──────────────────────────────────────────

@test "_w_repo_name_from_url: ssh url with .git" {
  result=$(_w_repo_name_from_url "git@github.com:org/my-project.git")
  [ "$result" = "my-project" ]
}

@test "_w_repo_name_from_url: https url with .git" {
  result=$(_w_repo_name_from_url "https://github.com/org/my-project.git")
  [ "$result" = "my-project" ]
}

@test "_w_repo_name_from_url: url without .git suffix" {
  result=$(_w_repo_name_from_url "https://github.com/org/my-project")
  [ "$result" = "my-project" ]
}

# ── worktree add ───────────────────────────────────────────────────

@test "w add: creates worktree for new branch" {
  cd "$REPO"
  worktree add test-feature 2>/dev/null
  [ -d "$WTS/test-feature" ]
}

@test "w add: new branch is based on main, not current HEAD" {
  cd "$REPO"
  worktree add diverged 2>/dev/null
  echo "x" >> "$WTS/diverged/README.md"
  git -C "$WTS/diverged" add README.md
  git -C "$WTS/diverged" commit -qm "diverged"

  cd "$WTS/diverged"
  worktree add fresh 2>/dev/null

  main_sha=$(git -C "$REPO" rev-parse main)
  fresh_sha=$(git -C "$WTS/fresh" rev-parse HEAD)
  [ "$fresh_sha" = "$main_sha" ]
}

@test "w add: checks out existing local branch" {
  git -C "$REPO" checkout -b existing -q
  git -C "$REPO" checkout main -q
  cd "$REPO"
  worktree add existing 2>/dev/null
  [ -d "$WTS/existing" ]
}

@test "w add: already exists switches without re-creating" {
  cd "$REPO"
  worktree add dup-branch 2>/dev/null
  run worktree add dup-branch
  [ "$status" -eq 0 ]
  [[ "$output" == *"Already exists"* ]]
}

@test "w add: no branch prints usage" {
  cd "$REPO"
  run worktree add ""
  [[ "$output" == *"usage:"* ]]
}

@test "w add: slash branches create nested directories" {
  cd "$REPO"
  worktree add fe/deep/nested 2>/dev/null
  [ -d "$WTS/fe/deep/nested" ]
}

@test "w add: runs setup commands when WORKTREE_ALLOW_REPO_COMMANDS=1" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.setup]]
run = "touch .setup-marker"
TOML
  cd "$REPO"
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  worktree add setup-test 2>/dev/null
  [ -f "$WTS/setup-test/.setup-marker" ]
}

# ── repo-command opt-in (setup) ────────────────────────────────────

_write_setup_toml() {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.setup]]
run = "touch .setup-marker"

[[profile.default.setup]]
run = "touch .setup-marker-2"
TOML
}

@test "opt-in: setup commands are skipped by default" {
  _write_setup_toml
  unset WORKTREE_ALLOW_REPO_COMMANDS
  cd "$REPO"
  run worktree add gated
  [ "$status" -eq 0 ]
  [ -d "$WTS/gated" ]
  [ ! -e "$WTS/gated/.setup-marker" ]
  [ ! -e "$WTS/gated/.setup-marker-2" ]
  [[ "$output" == *"Not running 2 setup command(s)"* ]]
  [[ "$output" == *"touch .setup-marker"* ]]
  [[ "$output" == *"WORKTREE_ALLOW_REPO_COMMANDS=1"* ]]
}

@test "opt-in: values other than 1 do not enable setup commands" {
  _write_setup_toml
  cd "$REPO"
  i=0
  for v in 0 true yes " 1" "" "11"; do
    i=$((i + 1))
    WORKTREE_ALLOW_REPO_COMMANDS="$v"
    worktree add "gated-$i" >/dev/null 2>&1
    cd "$REPO"
    [ -d "$WTS/gated-$i" ]
  done
  run find "$WTS" -name '.setup-marker*'
  [ -z "$output" ]
}

@test "opt-in: WORKTREE_ALLOW_REPO_COMMANDS=1 runs every setup command" {
  _write_setup_toml
  cd "$REPO"
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  run worktree add allowed
  [ "$status" -eq 0 ]
  [ -f "$WTS/allowed/.setup-marker" ]
  [ -f "$WTS/allowed/.setup-marker-2" ]
  [[ "$output" != *"Not running"* ]]
}

@test "opt-in: no skip notice when the profile has no setup commands" {
  printf '[profile.default]\nbranches = "*"\n' > "$REPO/.worktree.toml"
  cd "$REPO"
  run worktree add nocmds
  [ "$status" -eq 0 ]
  [[ "$output" != *"Not running"* ]]
}

# ── repo-command opt-in (dev: pre + window commands) ───────────────

# Logs each call; like tmux, new-session and new-window with -P print an id
# (@0, @1, ...) for the window they create.
_fake_tmux() {
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/tmux" <<FAKE
#!/bin/sh
printf '%s\n' "\$*" >> "$TEST_DIR/tmux.log"
[ "\$1" = has-session ] && exit 1
case " \$* " in
  *" -P "*) n=\$(grep -c -- ' -P ' "$TEST_DIR/tmux.log"); echo "@\$((n - 1))" ;;
esac
exit 0
FAKE
  chmod +x "$TEST_DIR/bin/tmux"
  : > "$TEST_DIR/tmux.log"
}

_write_dev_toml() {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.pre]]
run = "touch .pre-marker"

[[profile.default.windows]]
name = "server"
run = "echo window-cmd"
TOML
}

@test "opt-in: w dev skips pre and window commands by default" {
  _write_dev_toml
  _fake_tmux
  cd "$REPO"
  worktree add devgate >/dev/null 2>&1
  unset WORKTREE_ALLOW_REPO_COMMANDS
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/devgate"
  run worktree dev
  [ "$status" -eq 0 ]
  [ ! -e "$WTS/devgate/.pre-marker" ]
  [[ "$output" == *"Not running 1 pre command(s)"* ]]
  [[ "$output" == *"Not running 1 window command(s)"* ]]
  grep -q '^new-window .*-n server' "$TEST_DIR/tmux.log"
  run grep -c 'send-keys' "$TEST_DIR/tmux.log"
  [ "$output" = "0" ]
}

@test "opt-in: w dev runs pre and window commands with WORKTREE_ALLOW_REPO_COMMANDS=1" {
  _write_dev_toml
  _fake_tmux
  cd "$REPO"
  worktree add devallow >/dev/null 2>&1
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/devallow"
  run worktree dev
  [ "$status" -eq 0 ]
  [ -f "$WTS/devallow/.pre-marker" ]
  [[ "$output" != *"Not running"* ]]
  grep -q 'send-keys .*echo window-cmd Enter' "$TEST_DIR/tmux.log"
}

@test "opt-in: w dev aborts when an allowed pre command fails" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.pre]]
run = "false"
TOML
  _fake_tmux
  cd "$REPO"
  worktree add devfail >/dev/null 2>&1
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/devfail"
  run worktree dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"aborting session"* ]]
  run grep -c 'new-session' "$TEST_DIR/tmux.log"
  [ "$output" = "0" ]
}

# ── worktree shortcut (w <branch>) ─────────────────────────────────

@test "w <branch>: creates worktree if it doesn't exist" {
  cd "$REPO"
  worktree shortcut-branch 2>/dev/null
  [ -d "$WTS/shortcut-branch" ]
}

@test "w <branch>: switches without re-creating if it exists" {
  cd "$REPO"
  worktree shortcut-branch 2>/dev/null
  cd "$REPO"
  run worktree shortcut-branch
  [[ "$output" != *"Creating worktree"* ]]
}

# ── worktree cd ────────────────────────────────────────────────────

@test "w cd: changes into existing worktree" {
  cd "$REPO"
  worktree add cd-target 2>/dev/null
  cd "$REPO"
  worktree cd cd-target
  [ "$(pwd -P)" = "$(cd "$WTS/cd-target" && pwd -P)" ]
}

@test "w cd: fails for nonexistent worktree" {
  cd "$REPO"
  run worktree cd nonexistent
  [ "$status" -ne 0 ]
  [[ "$output" == *"No worktree"* ]]
}

# An existing branch's worktree is found with git (`git worktree list`),
# never assumed to be <worktrees>/<branch>.

@test "w cd <branch>: goes to the worktree git has the slash branch in, whatever its directory" {
  git -C "$REPO" worktree add -q -b feature/cdflat "$WTS/cd-flat"
  cd "$REPO"
  worktree cd feature/cdflat
  [ "$(pwd -P)" = "$WTS/cd-flat" ]
}

@test "w cd <branch>: never goes to a directory only because it has the branch's name" {
  # $WTS/foo holds branch bar; branch foo lives in $WTS/other
  git -C "$REPO" worktree add -q -b bar "$WTS/foo"
  git -C "$REPO" worktree add -q -b foo "$WTS/other"
  cd "$REPO"
  worktree cd foo
  [ "$(pwd -P)" = "$WTS/other" ]
}

@test "w cd <branch>: the main working tree's branch goes to the main working tree" {
  git -C "$REPO" worktree add -q -b side "$WTS/side"
  cd "$WTS/side"
  run worktree cd main
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked out in the main working tree"* ]]
  worktree cd main 2>/dev/null
  [ "$(pwd -P)" = "$REPO" ]
}

@test "w cd <branch>: a branch with no worktree fails closed, even with a directory of its name" {
  git -C "$REPO" branch lonely
  mkdir -p "$WTS/lonely"
  cd "$REPO"
  run worktree cd lonely
  [ "$status" -eq 1 ]
  [[ "$output" == *"No worktree has branch 'lonely' checked out"* ]]
  worktree cd lonely >/dev/null 2>&1 || true
  [ "$(pwd -P)" = "$REPO" ]
}

@test "w cd <branch>: a worktree git lists but whose directory is gone fails closed" {
  git -C "$REPO" worktree add -q -b gone "$WTS/gone-dir"
  rm -rf "$WTS/gone-dir"
  cd "$REPO"
  run worktree cd gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"git lists branch 'gone' as checked out in $WTS/gone-dir, which is not a usable worktree"* ]]
}

@test "w rm / w dev <branch>: a worktree git lists but whose directory is gone names the path" {
  git -C "$REPO" worktree add -q -b gone "$WTS/gone-dir"
  rm -rf "$WTS/gone-dir"
  cd "$REPO"
  run worktree rm gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"git lists branch 'gone' as checked out in $WTS/gone-dir, which is not a usable worktree"* ]]
  # the refusal is on stdout, like the other refusals of rm and dev (`run` merges the streams, so check it alone)
  [[ "$(worktree rm gone 2>/dev/null)" == *"which is not a usable worktree"* ]]
  printf '[profile.default]\nbranches = "*"\n' > "$REPO/.worktree.toml"
  run worktree dev gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"git lists branch 'gone' as checked out in $WTS/gone-dir, which is not a usable worktree"* ]]
  [[ "$(worktree dev gone 2>/dev/null)" == *"which is not a usable worktree"* ]]
}

@test "w <branch>: switches to the worktree git has the branch in instead of creating another" {
  git -C "$REPO" worktree add -q -b feature/goflat "$WTS/go-flat"
  cd "$REPO"
  run worktree feature/goflat
  [ "$status" -eq 0 ]
  [[ "$output" != *"Creating worktree"* ]]
  [ ! -e "$WTS/feature/goflat" ]
  worktree feature/goflat >/dev/null 2>&1
  [ "$(pwd -P)" = "$WTS/go-flat" ]
}

@test "w <branch>: the main working tree's branch switches there, no worktree is created" {
  git -C "$REPO" worktree add -q -b side "$WTS/side"
  cd "$WTS/side"
  run worktree main
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked out in the main working tree"* ]]
  [[ "$output" != *"Creating worktree"* ]]
  [[ "$output" != *"fatal"* ]]
  [ ! -e "$WTS/main" ]
  worktree main >/dev/null 2>&1
  [ "$(pwd -P)" = "$REPO" ]
}

@test "w <branch>: an existing branch with no worktree gets a new one under the worktrees dir" {
  git -C "$REPO" branch feature/fresh
  cd "$REPO"
  worktree feature/fresh >/dev/null 2>&1
  [ "$(pwd -P)" = "$WTS/feature/fresh" ]
  [ "$(git -C "$WTS/feature/fresh" symbolic-ref HEAD)" = "refs/heads/feature/fresh" ]
}

@test "w add <branch>: a branch checked out elsewhere switches there instead of failing" {
  git -C "$REPO" worktree add -q -b feature/addflat "$WTS/add-flat"
  cd "$REPO"
  run worktree add feature/addflat
  [ "$status" -eq 0 ]
  [[ "$output" == *"Already exists"* ]]
  [[ "$output" != *"fatal"* ]]
  [ ! -e "$WTS/feature/addflat" ]
  worktree add feature/addflat >/dev/null 2>&1
  [ "$(pwd -P)" = "$WTS/add-flat" ]
}

@test "w add <branch>: the main working tree's branch switches there" {
  git -C "$REPO" worktree add -q -b side "$WTS/side"
  cd "$WTS/side"
  run worktree add main
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked out in the main working tree"* ]]
  [[ "$output" != *"Already exists"* ]]
  [[ "$output" != *"fatal"* ]]
  [ ! -e "$WTS/main" ]
  [ "$(git -C "$REPO" worktree list --porcelain | grep -c '^worktree ')" = "2" ]
}

@test "w add <branch>: never uses a directory of the branch's name that has another branch" {
  git -C "$REPO" worktree add -q -b bar "$WTS/foo"
  git -C "$REPO" branch foo
  cd "$REPO"
  run worktree add foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"$WTS/foo already exists but does not have branch 'foo' checked out"* ]]
  [ "$(git -C "$WTS/foo" symbolic-ref HEAD)" = "refs/heads/bar" ]
  worktree add foo >/dev/null 2>&1 || true
  [ "$(pwd -P)" = "$REPO" ]
}

@test "w add <branch>: reuses an empty directory left by removing a worktree of a nested branch" {
  cd "$REPO"
  worktree add fe/x >/dev/null 2>&1
  echo "fe/x" | $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm fe/x" >/dev/null 2>&1
  [ ! -d "$WTS/fe/x" ]
  [ -d "$WTS/fe" ]
  cd "$REPO"
  run worktree add fe
  [ "$status" -eq 0 ]
  [ "$(git -C "$WTS/fe" symbolic-ref HEAD)" = "refs/heads/fe" ]
}

# ── worktree ls ────────────────────────────────────────────────────

@test "w ls: lists worktrees including branches" {
  cd "$REPO"
  worktree add ls-branch 2>/dev/null
  cd "$REPO"
  run worktree ls
  [[ "$output" == *"ls-branch"* ]]
}

@test "w ls: marks current worktree with ▶" {
  cd "$REPO"
  # run spawns a subshell; pass PWD explicitly so _w_ls_format can compare
  run $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$REPO' && worktree ls"
  [[ "$output" == *"▶"* ]]
}

# ── worktree rm ────────────────────────────────────────────────────

@test "w rm: removes worktree on correct confirmation" {
  cd "$REPO"
  worktree add rm-target 2>/dev/null
  cd "$REPO"
  echo "rm-target" | $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm rm-target" 2>/dev/null
  [ ! -d "$WTS/rm-target" ]
}

@test "w rm: aborts on wrong confirmation" {
  cd "$REPO"
  worktree add abort-branch 2>/dev/null
  cd "$REPO"
  run $W_SH -c "echo 'wrong' | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm abort-branch 2>&1)"
  [[ "$output" == *"Aborted"* ]]
  [ -d "$WTS/abort-branch" ]
}

@test "w rm: without a branch, removes the slash-branch worktree we are in" {
  cd "$REPO"
  worktree add feature/foo >/dev/null 2>&1
  mkdir -p "$WTS/feature/foo/sub"
  run $W_SH -c "echo 'feature/foo' | (. '$REPO_ROOT/w.sh' && cd '$WTS/feature/foo/sub' && worktree rm 2>&1)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"delete branch 'feature/foo'"* ]]
  [ ! -d "$WTS/feature/foo" ]
  run git -C "$REPO" show-ref --verify --quiet refs/heads/feature/foo
  [ "$status" -ne 0 ]
}

@test "w rm: leaves the worktree it removes, to the main repo" {
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  mkdir -p "$WTS/foo/sub"
  cd "$WTS/foo/sub"
  worktree rm foo <<< "foo" >/dev/null 2>&1
  [ ! -d "$WTS/foo" ]
  [ "$(pwd -P)" = "$(cd "$REPO" && pwd -P)" ]
}

@test "w rm: keeps the cwd in a sibling worktree whose name starts with the removed one" {
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  worktree add foo-bar >/dev/null 2>&1
  cd "$WTS/foo-bar"
  worktree rm foo <<< "foo" >/dev/null 2>&1
  [ ! -d "$WTS/foo" ]
  [ -d "$WTS/foo-bar" ]
  [ "$(pwd -P)" = "$(cd "$WTS/foo-bar" && pwd -P)" ]
}

@test "w rm: without a branch, a detached HEAD fails closed" {
  cd "$REPO"
  git -C "$REPO" worktree add --detach "$WTS/feature/detached" -q
  run $W_SH -c "echo 'feature' | (. '$REPO_ROOT/w.sh' && cd '$WTS/feature/detached' && worktree rm 2>&1)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEAD is detached"* ]]
  # the hint is a way out: not "specify a branch" (no branch has this worktree)
  [[ "$output" == *"git worktree remove '$WTS/feature/detached'"* ]]
  [[ "$output" != *"Specify a branch"* ]]
  [[ "$output" != *"Type the name"* ]]
  [ -d "$WTS/feature/detached" ]
}

@test "w rm: without a branch, works in a repo path with spaces" {
  local sp="$TEST_DIR/my repo"
  git clone -q "$TEST_DIR/remote.git" "$sp"
  cd "$sp"
  worktree add feature/spaced >/dev/null 2>&1
  [ -d "$TEST_DIR/my repo-worktrees/feature/spaced" ]
  cd "$TEST_DIR/my repo-worktrees/feature/spaced"
  run $W_SH -c 'echo "feature/spaced" | (. "$REPO_ROOT/w.sh" && worktree rm 2>&1)'
  [ "$status" -eq 0 ]
  [ ! -d "$TEST_DIR/my repo-worktrees/feature/spaced" ]
  run git -C "$sp" show-ref --verify --quiet refs/heads/feature/spaced
  [ "$status" -ne 0 ]
}

# An explicit branch is looked up in `git worktree list`, never mapped to
# <worktrees>/<branch>.

@test "w rm <branch>: removes the worktree git has the branch in, whatever its directory" {
  cd "$REPO"
  git -C "$REPO" worktree add -q -b feature/deep "$WTS/flat-dir"
  run $W_SH -c "echo feature/deep | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm feature/deep 2>&1)"
  [ "$status" -eq 0 ]
  [ ! -d "$WTS/flat-dir" ]
  run git -C "$REPO" show-ref --verify --quiet refs/heads/feature/deep
  [ "$status" -ne 0 ]
}

@test "w rm <branch>: never removes a worktree only because its directory has the branch's name" {
  cd "$REPO"
  # $WTS/foo holds branch bar; branch foo lives in $WTS/other
  git -C "$REPO" worktree add -q -b bar "$WTS/foo"
  git -C "$REPO" worktree add -q -b foo "$WTS/other"
  run $W_SH -c "echo foo | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm foo 2>&1)"
  [ "$status" -eq 0 ]
  [ -d "$WTS/foo" ]
  [ "$(git -C "$WTS/foo" symbolic-ref HEAD)" = "refs/heads/bar" ]
  [ ! -d "$WTS/other" ]
  run git -C "$REPO" show-ref --verify --quiet refs/heads/foo
  [ "$status" -ne 0 ]
}

@test "w rm <branch>: a branch with no worktree fails closed without prompting" {
  cd "$REPO"
  git -C "$REPO" branch lonely
  mkdir -p "$WTS/lonely"
  run $W_SH -c "echo lonely | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm lonely 2>&1)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No worktree has branch 'lonely' checked out"* ]]
  [[ "$output" != *"Type the name"* ]]
  [ -d "$WTS/lonely" ]
  git -C "$REPO" show-ref --verify --quiet refs/heads/lonely
}

@test "w rm <branch>: the branch of the main working tree is refused" {
  cd "$REPO"
  run $W_SH -c "echo main | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm main 2>&1)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"checked out in the main working tree ($REPO)"* ]]
  [[ "$output" != *"Type the name"* ]]
  git -C "$REPO" show-ref --verify --quiet refs/heads/main
}

@test "w rm <branch>: a worktree outside <repo>-worktrees is refused, as without a branch" {
  cd "$REPO"
  git -C "$REPO" worktree add -q -b elsewhere "$TEST_DIR/scratch-wt"
  run $W_SH -c "echo elsewhere | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm elsewhere 2>&1)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"outside $WTS"* ]]
  [[ "$output" != *"Type the name"* ]]
  [ -d "$TEST_DIR/scratch-wt" ]
  git -C "$REPO" show-ref --verify --quiet refs/heads/elsewhere
}

@test "w dev <branch>: a worktree outside <repo>-worktrees is refused" {
  _write_dev_toml
  _fake_tmux
  cd "$REPO"
  git -C "$REPO" worktree add -q -b elsewhere "$TEST_DIR/scratch-wt"
  PATH="$TEST_DIR/bin:$PATH" run worktree dev elsewhere
  [ "$status" -eq 1 ]
  [[ "$output" == *"outside $WTS"* ]]
  [[ "$output" != *"Starting dev session"* ]]
}

@test "w rm <branch>: the worktrees dir itself, or a sibling sharing its prefix, is not 'under' it" {
  cd "$REPO"
  git -C "$REPO" worktree add -q -b sib "$WTS-extra/sib"
  run $W_SH -c "echo sib | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm sib 2>&1)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"outside $WTS"* ]]
  [ -d "$WTS-extra/sib" ]
}

@test "_w_branch_worktree_path: a cd wrapper that prints cannot change the path" {
  cd "$REPO"
  git -C "$REPO" worktree add -q -b hooked "$WTS/hooked"
  cd() { echo "CD-NOISE"; command cd "$@"; }
  local got rc=0
  got=$(_w_branch_worktree_path "$REPO" hooked "$WTS") || rc=$?
  unset -f cd
  [ "$rc" -eq 0 ]
  [ "$got" = "$(command cd "$WTS/hooked" && pwd -P)" ]
}

@test "w dev <branch>: starts the session in the worktree git has the slash branch in" {
  _write_dev_toml
  _fake_tmux
  git -C "$REPO" worktree add -q -b feature/devdeep "$WTS/devflat"
  PATH="$TEST_DIR/bin:$PATH"
  cd "$REPO"
  run worktree dev feature/devdeep
  [ "$status" -eq 0 ]
  grep -q -- "^new-session -d -s repo-feature-devdeep -c $WTS/devflat " "$TEST_DIR/tmux.log"
}

@test "w dev <branch>: a branch with no worktree fails closed" {
  _write_dev_toml
  _fake_tmux
  git -C "$REPO" branch devlonely
  mkdir -p "$WTS/devlonely"
  PATH="$TEST_DIR/bin:$PATH"
  cd "$REPO"
  run worktree dev devlonely
  [ "$status" -eq 1 ]
  [[ "$output" == *"No worktree has branch 'devlonely' checked out"* ]]
  run grep -c 'new-session' "$TEST_DIR/tmux.log"
  [ "$output" = "0" ]
}

@test "w dev: without a branch, uses the slash branch checked out here" {
  _write_dev_toml
  _fake_tmux
  cd "$REPO"
  worktree add feature/devslash >/dev/null 2>&1
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/feature/devslash"
  run worktree dev
  [ "$status" -eq 0 ]
  grep -q -- '-s repo-feature-devslash ' "$TEST_DIR/tmux.log"
}

@test "w dev: without a branch, a detached HEAD fails closed" {
  _write_dev_toml
  _fake_tmux
  git -C "$REPO" worktree add --detach "$WTS/feature/devdetached" -q
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/feature/devdetached"
  run worktree dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEAD is detached"* ]]
  run grep -c 'new-session' "$TEST_DIR/tmux.log"
  [ "$output" = "0" ]
}

# ── worktree dev ───────────────────────────────────────────────────

@test "w dev: fails without .worktree.toml" {
  cd "$REPO"
  worktree add dev-test 2>/dev/null
  cd "$WTS/dev-test"
  run worktree dev
  [[ "$output" == *"No .worktree.toml"* ]]
}

@test "w dev: fails without tmux when config exists" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.windows]]
name = "shell"
run = "echo hi"
TOML
  cd "$REPO"
  worktree add tmux-test 2>/dev/null
  local nopath
  nopath="$(_path_without_tmux)"
  run $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$WTS/tmux-test' && PATH='$nopath' worktree dev 2>&1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"tmux not installed"* ]]
  [[ "$output" != *"Starting dev session"* ]]
}

# ── interactive picker ─────────────────────────────────────────────

# A fake fzf that prints the listed line mentioning $FZF_PICK, as selecting it
# would, so the picker runs without a terminal.
_fake_fzf() {
  mkdir -p "$TEST_DIR/fake-bin"
  cat > "$TEST_DIR/fake-bin/fzf" <<'EOS'
#!/bin/sh
grep -F -- "$FZF_PICK" | head -n 1
EOS
  chmod +x "$TEST_DIR/fake-bin/fzf"
}

@test "w (bare): the fzf pick changes the caller's directory" {
  _fake_fzf
  git -C "$REPO" worktree add "$WTS/pick-me" -b pick-me -q
  run $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$REPO' && PATH='$TEST_DIR/fake-bin':\$PATH FZF_PICK=pick-me worktree >/dev/null 2>&1; echo \"status=\$? pwd=\$(pwd -P)\""
  [ "$status" -eq 0 ]
  [ "$output" = "status=0 pwd=$WTS/pick-me" ]
}

@test "w (bare): an empty fzf selection leaves the directory alone" {
  _fake_fzf
  run $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$REPO' && PATH='$TEST_DIR/fake-bin':\$PATH FZF_PICK=no-such-line worktree >/dev/null 2>&1; echo \"pwd=\$(pwd -P)\""
  [ "$output" = "pwd=$(cd "$REPO" && pwd -P)" ]
}

@test "w: an interrupt removes the cd temp file" {
  mkdir -p "$TEST_DIR/fake-bin" "$TEST_DIR/tmp"
  # Stands in for Ctrl-C, which the terminal delivers to every process of the
  # foreground job. The harness runs worktree as a job of its own (set -m
  # gives it a process group named by its pid, written to a file), and the
  # fake fzf signals that whole group once the pid file exists. The pid comes
  # from the harness, not from walking the process tree, and the fake fzf
  # waits for it instead of guessing, so nothing depends on timing.
  cat > "$TEST_DIR/fake-bin/fzf" <<'EOS'
#!/bin/sh
n=0
while [ ! -s "$JOB_PID_FILE" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -INT "-$(cat "$JOB_PID_FILE")"
sleep 5
EOS
  chmod +x "$TEST_DIR/fake-bin/fzf"
  export JOB_PID_FILE="$TEST_DIR/job.pid"
  : > "$JOB_PID_FILE"
  # bash on purpose, not $W_SH: dash and busybox ash refuse `set -m` without a terminal (no job control)
  run bash -c "set -m; exec 2>/dev/null; source '$REPO_ROOT/w.sh'; cd '$REPO' || exit 99; PATH='$TEST_DIR/fake-bin':\$PATH TMPDIR='$TEST_DIR/tmp' worktree >/dev/null 2>&1 & echo \$! > '$JOB_PID_FILE'; wait \$!; echo \"status=\$?\""
  left=$(ls "$TEST_DIR/tmp")
  printf 'interrupt test: output=[%s] left=[%s]\n' "$output" "$left" >&3
  [ -z "$left" ]
  [ "$output" = "status=130" ]
}

# ── tmux sessions are matched by exact name ────────────────────────
#
# These use the real tmux against the private server under TEST_DIR (see
# setup). A plain `-t name` also matches a session whose name only starts with
# `name`; worktree must never kill or attach such a session.

# Start a detached session on the private server. Its output and bats' fd 3
# are closed so the server cannot keep bats' pipes open.
_tmux_session() {
  "$REAL_TMUX" new-session -d -s "$1" </dev/null >/dev/null 2>&1 3>&-
}

# Skip a real-tmux test when tmux is missing; with WORKTREE_TEST_REQUIRE_TMUX=1
# (make test-tmux, the CI tmux matrix) a missing tmux fails it instead.
_need_tmux() {
  [ -n "$REAL_TMUX" ] && return 0
  if [ "${WORKTREE_TEST_REQUIRE_TMUX:-}" = 1 ]; then
    echo "tmux not installed (WORKTREE_TEST_REQUIRE_TMUX=1)" >&2
    return 1
  fi
  skip "tmux not installed"
}

_tmux_has() {
  "$REAL_TMUX" has-session -t "=$1" </dev/null >/dev/null 2>&1 3>&-
}

# A tmux on PATH that passes everything to the real tmux, except that
# attach-session (which needs a terminal) logs the session its target
# resolves to (list-windows takes a target-session, as attach-session does).
_attach_logging_tmux() {
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/tmux" <<FAKE
#!/bin/sh
if [ "\$1" = attach-session ]; then
  [ "\$2" = -t ] || exit 1
  "$REAL_TMUX" list-windows -t "\$3" -F '#{session_name}' 2>/dev/null | head -n 1 >> "$TEST_DIR/attach.log"
  exit
fi
exec "$REAL_TMUX" "\$@"
FAKE
  chmod +x "$TEST_DIR/bin/tmux"
  : > "$TEST_DIR/attach.log"
}

@test "tmux exact: w rm does not kill a session that only starts with the name" {
  _need_tmux
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  _tmux_session repo-foo-bar
  run $W_SH -c "echo foo | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm foo 2>&1)"
  [ "$status" -eq 0 ]
  [ ! -d "$WTS/foo" ]
  _tmux_has repo-foo-bar
}

@test "tmux exact: w rm kills its own session and leaves the longer one" {
  _need_tmux
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  _tmux_session repo-foo-bar
  _tmux_session repo-foo
  run $W_SH -c "echo foo | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm foo 2>&1)"
  [ "$status" -eq 0 ]
  run _tmux_has repo-foo
  [ "$status" -ne 0 ]
  _tmux_has repo-foo-bar
}

@test "tmux exact: w dev does not attach a session that only starts with the name" {
  _need_tmux
  _write_dev_toml
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  _tmux_session repo-foo-bar
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/foo"
  run worktree dev
  [ "$status" -eq 0 ]
  [[ "$output" != *"Reattaching"* ]]
  [ "$(cat "$TEST_DIR/attach.log")" = "repo-foo" ]
  _tmux_has repo-foo
  # the new windows went to repo-foo, none to repo-foo-bar
  [ "$("$REAL_TMUX" list-windows -t =repo-foo-bar -F x 3>&- | wc -l | tr -d ' ')" = "1" ]
  [ "$("$REAL_TMUX" list-windows -t =repo-foo -F '#W' 3>&- | tr '\n' ' ')" = "shell server " ]
}

@test "tmux exact: w dev reattaches its own session, not the longer one" {
  _need_tmux
  _write_dev_toml
  cd "$REPO"
  worktree add foo >/dev/null 2>&1
  _tmux_session repo-foo-bar
  _tmux_session repo-foo
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/foo"
  run worktree dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"Reattaching to repo-foo"* ]]
  [ "$(cat "$TEST_DIR/attach.log")" = "repo-foo" ]
}

# ── tmux session names tmux would rewrite ──────────────────────────
#
# tmux stores a session name with '.' and ':' as '_' (and escapes '\\', '$'
# and control characters), so worktree must use that stored form everywhere.

@test "tmux names: _w_tmux_name maps what tmux rewrites or escapes to _" {
  [ "$(_w_tmux_name 'my.re:po-fix/v1.2')" = "my_re_po-fix/v1_2" ]
  # a replaced byte other than . and : adds a checksum of the original (below)
  [[ "$(_w_tmux_name "$(printf 'a\\b$c\tdé e')")" == "a_b_c_d__ e-"[0-9]* ]]
  [ "$(_w_tmux_name 'plain-name_09 ok')" = "plain-name_09 ok" ]
}

@test "tmux names: different non-ASCII names of the same length stay different sessions" {
  local a b
  a=$(_w_session_name /x/repo 日本語)
  b=$(_w_session_name /x/repo 한국어)
  [ "$a" != "$b" ]
  [[ "$a" == "repo-_________-"[0-9]* ]]
  [ "$a" = "$(_w_session_name /x/repo 日本語)" ]     # stable
  # names that only differ in what tmux itself rewrites ('.' and ':') need no suffix
  [ "$(_w_session_name /x/repo 'a.b')" = "repo-a_b" ]
  # \\ and $ collide with '_' the same way
  [ "$(_w_tmux_name 'a_b')" != "$(_w_tmux_name 'a$b')" ]
}

@test "tmux names: _w_tmux_name maps # (a tmux format) and ; (a tmux command separator) to _" {
  # the exact cksums are pinned in tests/test-w.zsh too: both variants give the same name
  [ "$(_w_tmux_name 'issue#S;')" = "issue_S_-33113148" ]
  [ "$(_w_tmux_name 'a;b#{session_id}c##')" = "a_b_{session_id}c__-2271718839" ]
  # replaced bytes keep names apart: `a#b` and `a_b` are different sessions
  [ "$(_w_tmux_name 'a#b')" != "$(_w_tmux_name 'a_b')" ]
}

@test "tmux names: _w_tmux_dir escapes a -c directory tmux would expand or split" {
  [ "$(_w_tmux_dir '/x/issue#S;')" = "/x/issue##S;/" ]
  [ "$(_w_tmux_dir '/x/a##b#{host}')" = "/x/a####b##{host}" ]
  [ "$(_w_tmux_dir '/x/plain dir;x')" = "/x/plain dir;x" ]
}

@test "tmux names: the session override is made tmux-safe too" {
  [ "$(_w_session_name /x/my.repo fix/v1.2)" = "my_repo-fix-v1_2" ]
  [ "$(_w_session_name /x/repo b 'my.session:1')" = "my_session_1" ]
}

@test "tmux names: w dev and w rm work with . and : in the repo and . in the branch" {
  _need_tmux
  local r="$TEST_DIR/my.re:po" s="my_re_po-fix-v1_2"
  git clone -q "$TEST_DIR/remote.git" "$r"
  REPO="$r" _write_dev_toml
  cd "$r"
  worktree add fix/v1.2 >/dev/null 2>&1
  [ -d "$r-worktrees/fix/v1.2" ]
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  cd "$r-worktrees/fix/v1.2"

  run worktree dev
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/attach.log")" = "$s" ]
  [ "$("$REAL_TMUX" list-windows -t "=$s" -F '#W' 3>&- | tr '\n' ' ')" = "shell server " ]
  [[ "$output" == *"Starting dev session: $s "* ]]

  # the second run finds the same session instead of creating another
  : > "$TEST_DIR/attach.log"
  run worktree dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"Reattaching to $s"* ]]
  [ "$(cat "$TEST_DIR/attach.log")" = "$s" ]
  [ "$("$REAL_TMUX" list-sessions -F x 3>&- | wc -l | tr -d ' ')" = "1" ]

  run $W_SH -c "echo fix/v1.2 | (. '$REPO_ROOT/w.sh' && cd '$r' && worktree rm fix/v1.2 2>&1)"
  [ "$status" -eq 0 ]
  run _tmux_has "$s"
  [ "$status" -ne 0 ]
}

# tmux expands formats (#S, #{...}, ##) in a new session's name (2.9a and
# later; 3.8 also drops a trailing #) and in -c directories, and takes an
# argument ending in ; as a command separator: such a branch got a session no
# target names, started in the wrong directory.
@test "tmux names: w dev and w rm work with # and ; in the branch" {
  _need_tmux
  local b='issue#S;' s
  # '#' and ';' are replaced, so the name carries the cksum of the original
  s="repo-issue_S_-$(printf '%s' "repo-$b" | cksum | cut -d' ' -f1)"
  _write_dev_toml
  cd "$REPO"
  worktree add "$b" >/dev/null 2>&1
  [ -d "$WTS/$b" ]
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/$b"

  run worktree dev
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/attach.log")" = "$s" ]
  [ "$("$REAL_TMUX" list-sessions -F '#{session_name}' 3>&-)" = "$s" ]
  [ "$("$REAL_TMUX" list-windows -t "=$s" -F '#W' 3>&- | tr '\n' ' ')" = "shell server " ]
  # both windows' shells start in the worktree, not a format-expanded path
  [ "$("$REAL_TMUX" list-panes -s -t "=$s" -F '#{pane_current_path}' 3>&- | sort -u)" = "$WTS/$b" ]

  : > "$TEST_DIR/attach.log"
  run worktree dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"Reattaching to $s"* ]]
  [ "$("$REAL_TMUX" list-sessions -F x 3>&- | wc -l | tr -d ' ')" = "1" ]

  run $W_SH -c "echo '$b' | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm '$b' 2>&1)"
  [ "$status" -eq 0 ]
  run _tmux_has "$s"
  [ "$status" -ne 0 ]
}

# The pane text of the window named $2 in session $1, once it shows $3 (polled
# for up to 10s: the window's shell runs the typed command when it starts);
# with no $3, as it is now. -J joins the lines tmux wrapped at the pane's width
# (80 columns when detached), so a long prompt cannot split a command in two.
_window_text() {
  local id='' n=0 text=''
  # one window per line: its id, a space, its name (tmux escapes a tab in -F)
  id=$("$REAL_TMUX" list-windows -t "=$1" -F '#{window_id} #{window_name}' 3>&- |
    awk -v n="$2" '{ id = $1; sub(/^[^ ]* /, ""); if ($0 == n) print id }')
  [ -n "$id" ] || return 1
  while [ "$n" -lt 50 ]; do
    text=$("$REAL_TMUX" capture-pane -p -J -t "$id" 3>&-)
    case "$text" in *"${3:-}"*) break ;; esac
    sleep 0.2; n=$((n + 1))
  done
  printf '%s' "$text"
}

# A window name with '.' (a pane separator) or ':' (a session separator) broke
# `=session:name` targets, so its command went nowhere; windows are now
# targeted by the id tmux prints when it creates them.
@test "tmux names: w dev sends each window's command to that window, whatever its name" {
  _need_tmux
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.windows]]
name = "a.b"
run = "echo A1""MARK"

[[profile.default.windows]]
name = "c:d"
run = "echo C2""MARK"

[[profile.default.windows]]
name = "plain"
run = "echo P3""MARK"
TOML
  cd "$REPO"
  worktree add winnames >/dev/null 2>&1
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  # the windows' shells: sh with no ~/.profile or $ENV, so only the typed
  # commands run (tmux starts them as login shells, so a system profile still
  # may, e.g. macOS /etc/bashrc's PS1: see _shows_cmd)
  mkdir -p "$TEST_DIR/home"
  export SHELL=/bin/sh HOME="$TEST_DIR/home" ENV=
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  cd "$WTS/winnames"
  run worktree dev
  [ "$status" -eq 0 ]
  local s=repo-winnames
  [ "$(cat "$TEST_DIR/attach.log")" = "$s" ]
  [ "$("$REAL_TMUX" list-windows -t "=$s" -F '#W' 3>&- | tr '\n' ' ')" = "shell a.b c:d plain " ]
  # the shell window is selected
  [ "$("$REAL_TMUX" list-windows -t "=$s" -F '#{window_active}#W' 3>&- | grep '^1')" = "1shell" ]

  _window_shows_only "$s" a.b A1
  _window_shows_only "$s" c:d C2
  _window_shows_only "$s" plain P3
  # checked last, after the other windows' commands have run
  _window_shows_only "$s" shell ''
}

# Whether pane text $1 shows the command of the window tagged $2 (A1, C2 or
# P3): the line typed into the pane (echo A1""MARK) or what it printed
# (A1MARK). Never the bare tag: tmux starts each window's sh as a login shell,
# so on macOS /etc/profile sources /etc/bashrc, whose PS1 ('\h:\W \u\$ ') shows
# the runner's random hostname (sjc20-...-BA1F55C42D57 has an A1 in it).
_shows_cmd() {
  case "$1" in *"$2MARK"* | *"$2\"\"MARK"*) return 0 ;; esac
  return 1
}

# The window named $2 in session $1 shows the command tagged $3 (once it has
# run) and no other window's; with $3 empty, no command at all.
_window_shows_only() {
  local t tag bad=''
  t=$(_window_text "$1" "$2" "${3:+${3}MARK}")
  if [ -n "$3" ] && ! _shows_cmd "$t" "$3"; then bad="$bad missing:$3"; fi
  for tag in A1 C2 P3; do
    [ "$tag" = "$3" ] && continue
    if _shows_cmd "$t" "$tag"; then bad="$bad stray:$tag"; fi
  done
  [ -z "$bad" ] && return 0
  echo "window $2:$bad" >&2
  _tmux_names_diag "$1"
  return 1
}

# Failure diagnostics for the test above: every window's id, index, name and
# pane text, the tmux version, the system and the shell the windows run.
_tmux_names_diag() {
  local w
  {
    echo "== tmux -V: $("$REAL_TMUX" -V 3>&-)"
    echo "== uname: $(uname -a)"
    echo "== /bin/sh: $(ls -l /bin/sh)"
    echo "== list-windows:"
    "$REAL_TMUX" list-windows -t "=$1" -F '#{window_id} #{window_index} #{window_active} #W #{pane_id} #{pane_current_command} #{pane_start_command}' 3>&-
    for w in $("$REAL_TMUX" list-windows -t "=$1" -F '#{window_id}' 3>&-); do
      echo "== capture-pane -p -t $w:"
      "$REAL_TMUX" capture-pane -p -t "$w" 3>&- | sed 's/^/| /'
      echo "== capture-pane -p -S - -t $w (with history):"
      "$REAL_TMUX" capture-pane -p -S - -t "$w" 3>&- | sed 's/^/| /'
    done
  } >&2
}

# A profile's `session` override names the session w dev makes; w rm must
# look it up the same way and kill that session, not the default name.
@test "tmux names: w rm kills the session a profile's session override names, and only it" {
  _need_tmux
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.fe]
branches = "fe/*"
session = "custom.sess"

[[profile.fe.windows]]
name = "server"

[profile.default]
branches = "*"
TOML
  cd "$REPO"
  worktree add fe/login >/dev/null 2>&1
  _attach_logging_tmux
  PATH="$TEST_DIR/bin:$PATH"
  cd "$WTS/fe/login"
  run worktree dev
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/attach.log")" = "custom_sess" ]
  # the default name and a longer name next to it must survive w rm
  _tmux_session repo-fe-login
  _tmux_session custom_sess-2
  cd "$REPO"
  run $W_SH -c "echo fe/login | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm fe/login 2>&1)"
  [ "$status" -eq 0 ]
  [ ! -d "$WTS/fe/login" ]
  run _tmux_has custom_sess
  [ "$status" -ne 0 ]
  _tmux_has repo-fe-login
  _tmux_has custom_sess-2
}

@test "w rm: the confirmation says a profile's shared session will be killed, only for an override" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.fe]
branches = "fe/*"
session = "shared"

[profile.default]
branches = "*"
TOML
  cd "$REPO"
  worktree add fe/one >/dev/null 2>&1
  worktree add plain >/dev/null 2>&1
  cd "$REPO"
  run $W_SH -c "echo no | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm fe/one 2>&1)"
  [[ "$output" == *"kills the tmux session 'shared'"* ]]
  run $W_SH -c "echo no | (. '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm plain 2>&1)"
  [[ "$output" == *"Type the name to confirm"* ]]
  [[ "$output" != *"kills the tmux session"* ]]
}

# ── worktree outside a repo ────────────────────────────────────────

@test "w add: errors outside a git repo" {
  cd "$TEST_DIR"
  run worktree add test
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not in a git repository"* ]]
}

@test "w (bare): falls back gracefully outside a git repo" {
  local nopath
  nopath="$(_path_without_tmux)"
  run $W_SH -c ". '$REPO_ROOT/w.sh' && cd '$TEST_DIR' && PATH='$nopath' worktree 2>&1"
  [[ "$output" != *"Not in a git repository"* ]]
  [[ "$output" == *"fzf not installed"* ]]
}

@test "w ls: lists all worktrees when outside a git repo" {
  cd "$REPO"
  worktree add outside-test 2>/dev/null
  cd "$TEST_DIR"
  run worktree ls
  [ "$status" -eq 0 ]
  [[ "$output" != *"Not in a git repository"* ]]
  [[ "$output" != *"fzf not installed"* ]]
}

# ── worktree help ──────────────────────────────────────────────────

# The help tests run from TEST_DIR, which is not a git repository, so they do
# not depend on where bats was started.

@test "w help: shows usage" {
  cd "$TEST_DIR"
  run worktree help
  [ "$status" -eq 0 ]
  local plain
  plain="$(_plain "$output")"
  [[ "$plain" == *"git worktree helper"* ]]
  [[ "$plain" == *"worktree dev"* ]]
  [[ "$plain" == *"worktree clone"* ]]
  [[ "$plain" == *"worktree sync"* ]]
  [[ "$plain" == *"w, wt"* ]]
}

@test "w add --help: shows subcommand help" {
  cd "$TEST_DIR"
  run worktree add --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Create a new worktree"* ]]
}

@test "w rm --help: shows subcommand help" {
  cd "$TEST_DIR"
  run worktree rm --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Remove a worktree"* ]]
}

@test "w dev --help: shows subcommand help" {
  cd "$TEST_DIR"
  run worktree dev --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Launch a tmux dev session"* ]]
}

@test "w cd --help: shows subcommand help" {
  cd "$TEST_DIR"
  run worktree cd --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Change directory"* ]]
}

@test "w ls --help: shows subcommand help" {
  cd "$TEST_DIR"
  run worktree ls --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"List worktrees"* ]]
}

@test "help tests: TEST_DIR is not inside a git repository" {
  cd "$TEST_DIR"
  run git rev-parse --git-dir
  [ "$status" -ne 0 ]
}

# ── worktree clone ─────────────────────────────────────────────────

@test "w clone: clones bare repo" {
  cd "$TEST_DIR"
  run worktree clone "$TEST_DIR/remote.git"
  [[ "$output" == *"📦"* ]]
  [[ "$output" == *"Ready"* ]]
  [ -d "$TEST_DIR/remote" ]
}

@test "w clone: creates worktree when branch given" {
  cd "$TEST_DIR"
  run worktree clone "$TEST_DIR/remote.git" fe/feature
  [[ "$output" == *"🌿"* ]]
  [ -d "$TEST_DIR/remote-worktrees/fe/feature" ]
}

@test "w clone: errors when destination already exists" {
  cd "$TEST_DIR"
  worktree clone "$TEST_DIR/remote.git" 2>/dev/null
  run worktree clone "$TEST_DIR/remote.git"
  [[ "$output" == *"already exists"* ]]
}

@test "w clone: no url prints usage" {
  run worktree clone
  [[ "$output" == *"usage:"* ]]
}

@test "w clone --help: shows help" {
  run worktree clone --help
  [[ "$output" == *"Clone a repository"* ]]
}

# ── _w_resolve_pr_url ─────────────────────────────────────────────

@test "_w_resolve_pr_url: returns 1 for plain branch name" {
  run _w_resolve_pr_url "feat/login"
  [ "$status" -eq 1 ]
}

@test "_w_resolve_pr_url: returns 1 for non-github url" {
  run _w_resolve_pr_url "https://gitlab.com/org/repo/merge_requests/42"
  [ "$status" -eq 1 ]
}

@test "_w_resolve_pr_url: returns 1 for empty input" {
  run _w_resolve_pr_url ""
  [ "$status" -eq 1 ]
}

@test "_w_resolve_pr_url: errors when gh not installed" {
  run $W_SH -c ". '$REPO_ROOT/w.sh' && GITHUB_CMD=wt-test-no-such-gh _w_resolve_pr_url 'https://github.com/org/repo/pull/42' 2>&1"
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "_w_resolve_pr_url: normalizes /pulls/ to /pull/ in error message" {
  # gh is made unavailable (GITHUB_CMD points nowhere) so we can only confirm the URL is normalised
  # before gh is called (visible in the error output)
  run $W_SH -c ". '$REPO_ROOT/w.sh' && GITHUB_CMD=wt-test-no-such-gh _w_resolve_pr_url 'https://github.com/org/repo/pulls/42' 2>&1"
  # Returns non-zero (gh not found), but must NOT output /pulls/ in any
  # gh-related message — the URL was already normalised before that call
  [[ "$output" != *"/pulls/"* ]]
}

@test "_w_resolve_pr_url: accepts http:// PR URL" {
  run $W_SH -c ". '$REPO_ROOT/w.sh' && GITHUB_CMD=wt-test-no-such-gh _w_resolve_pr_url 'http://github.com/org/repo/pull/1' 2>&1"
  # gh not installed, but we get the gh error (not "not a PR URL")
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "_w_resolve_pr_url: accepts trailing-slash URL" {
  run $W_SH -c ". '$REPO_ROOT/w.sh' && GITHUB_CMD=wt-test-no-such-gh _w_resolve_pr_url 'https://github.com/org/repo/pull/42/' 2>&1"
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "_w_resolve_pr_url: rejects url missing PR number" {
  run _w_resolve_pr_url "https://github.com/org/repo/pull/"
  [ "$status" -eq 1 ]
}

# ── w add: remote branch tracking ─────────────────────────────────

@test "w add: tracks remote branch that exists on origin" {
  # Push a branch to the remote so it appears as a remote ref
  git -C "$REPO" checkout -b remote-only -q
  echo "remote" > "$REPO/remote-file.txt"
  git -C "$REPO" add remote-file.txt
  git -C "$REPO" commit -qm "remote branch commit"
  git -C "$REPO" push origin remote-only -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D remote-only -q

  cd "$REPO"
  worktree add remote-only 2>/dev/null
  [ -d "$WTS/remote-only" ]
  # The worktree should be on the remote-only branch
  branch=$(git -C "$WTS/remote-only" rev-parse --abbrev-ref HEAD)
  [ "$branch" = "remote-only" ]
}

@test "w add: remote branch has upstream tracking set" {
  git -C "$REPO" checkout -b tracked-remote -q
  echo "x" > "$REPO/tracked.txt"
  git -C "$REPO" add tracked.txt
  git -C "$REPO" commit -qm "tracked"
  git -C "$REPO" push origin tracked-remote -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D tracked-remote -q

  cd "$REPO"
  worktree add tracked-remote 2>/dev/null
  upstream=$(git -C "$WTS/tracked-remote" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)
  [ "$upstream" = "origin/tracked-remote" ]
}

@test "w add: shows tracking message for remote branch" {
  git -C "$REPO" checkout -b msg-remote -q
  echo "x" > "$REPO/msg.txt"
  git -C "$REPO" add msg.txt
  git -C "$REPO" commit -qm "msg"
  git -C "$REPO" push origin msg-remote -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D msg-remote -q

  cd "$REPO"
  run worktree add msg-remote
  [[ "$output" == *"tracking origin/msg-remote"* ]]
}

# ── w add PR URL (no gh CLI) ───────────────────────────────────────

@test "w add: PR URL without gh CLI prints error" {
  cd "$REPO"
  GITHUB_CMD=wt-test-no-such-gh run worktree add 'https://github.com/org/repo/pull/1'
  [ "$status" -eq 1 ]
  [[ "$output" == *"gh CLI not installed"* ]]
  # fails closed: no worktree named after the URL
  [ ! -e "$WTS/https:" ]
  run git -C "$REPO" worktree list
  [[ "$output" != *"github.com"* ]]
}

@test "w <pr-url>: PR URL shortcut without gh CLI prints error" {
  cd "$REPO"
  GITHUB_CMD=wt-test-no-such-gh run worktree 'https://github.com/org/repo/pull/1'
  [ "$status" -eq 1 ]
  [ ! -e "$WTS/https:" ]
  [[ "$output" == *"gh CLI not installed"* ]]
}

# ── gh command override (GITHUB_CMD, then GH_CMD, then gh) ─────────

_fake_gh() {
  # _fake_gh <name> <branch-to-print>
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/$1" <<FAKE
#!/bin/sh
printf '%s %s\n' "$1" "\$*" >> "$TEST_DIR/gh.log"
printf '%s' "$2"
FAKE
  chmod +x "$TEST_DIR/bin/$1"
}

_gh_setup() {
  _fake_gh fake-gh-a branch-a
  _fake_gh fake-gh-b branch-b
  _fake_gh gh branch-plain
  : > "$TEST_DIR/gh.log"
  PATH="$TEST_DIR/bin:$PATH"
  unset GITHUB_CMD GH_CMD
}

@test "gh override: GITHUB_CMD wins over GH_CMD" {
  _gh_setup
  GITHUB_CMD=fake-gh-a GH_CMD=fake-gh-b run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ "$output" = "branch-a" ]
  run grep -c '^fake-gh-b' "$TEST_DIR/gh.log"
  [ "$output" = "0" ]
}

@test "gh override: GH_CMD is used when GITHUB_CMD is unset" {
  _gh_setup
  GH_CMD=fake-gh-b run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ "$output" = "branch-b" ]
}

@test "gh override: empty GITHUB_CMD counts as unset" {
  _gh_setup
  GITHUB_CMD='' GH_CMD=fake-gh-b run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ "$output" = "branch-b" ]
}

@test "gh override: falls back to plain gh when neither is set" {
  _gh_setup
  run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ "$output" = "branch-plain" ]
  grep -q '^gh pr view' "$TEST_DIR/gh.log"
}

@test "gh override: empty GITHUB_CMD and GH_CMD fall back to gh" {
  _gh_setup
  GITHUB_CMD='' GH_CMD='' run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ "$output" = "branch-plain" ]
}

@test "gh override: value is a command line split into words" {
  _gh_setup
  GITHUB_CMD="fake-gh-a --profile work" run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  grep -q '^fake-gh-a --profile work pr view ' "$TEST_DIR/gh.log"
}

@test "gh override: passes the normalised PR URL and an explicit -R owner/repo" {
  _gh_setup
  GITHUB_CMD=fake-gh-a run _w_resolve_pr_url 'https://github.com/acme/widgets/pulls/7/'
  [ "$status" -eq 0 ]
  grep -qF 'fake-gh-a pr view https://github.com/acme/widgets/pull/7 -R acme/widgets --json headRefName' "$TEST_DIR/gh.log"
}

@test "gh override: a missing override command fails closed and is named" {
  _gh_setup
  GITHUB_CMD=wt-test-no-such-gh GH_CMD=fake-gh-b run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 2 ]
  [[ "$output" == *"wt-test-no-such-gh"* ]]
  [[ "$output" == *"gh CLI not installed"* ]]
  [ ! -s "$TEST_DIR/gh.log" ]
}

@test "gh override: plain gh missing from PATH is reported" {
  mkdir -p "$TEST_DIR/empty-bin"
  run env -i PATH="$TEST_DIR/empty-bin" "$BASH" -c ". '$REPO_ROOT/w.sh'; _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7' 2>&1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"gh CLI not installed"* ]]
  [[ "$output" == *"'gh' not found"* ]]
}

@test "gh override: empty output from gh is a resolve failure" {
  _gh_setup
  _fake_gh fake-gh-empty ""
  GITHUB_CMD=fake-gh-empty run _w_resolve_pr_url 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 2 ]
  [[ "$output" == *"Failed to resolve PR URL"* ]]
}

@test "gh override: w add stops when gh returns no branch" {
  _gh_setup
  _fake_gh fake-gh-empty ""
  cd "$REPO"
  GITHUB_CMD=fake-gh-empty run worktree add 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to resolve PR URL"* ]]
  [ ! -e "$WTS/https:" ]
}

@test "gh override: w add resolves the PR branch through the override" {
  _gh_setup
  cd "$REPO"
  GITHUB_CMD=fake-gh-a run worktree add 'https://github.com/acme/widgets/pull/7'
  [ "$status" -eq 0 ]
  [ -d "$WTS/branch-a" ]
}

# ── _w_resolve_branch_url ─────────────────────────────────────────

@test "_w_resolve_branch_url: extracts simple branch from tree URL" {
  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/main")
  [ "$result" = "main" ]
}

@test "_w_resolve_branch_url: extracts slash branch from tree URL" {
  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/feat/my-feature")
  [ "$result" = "feat/my-feature" ]
}

@test "_w_resolve_branch_url: extracts deeply nested branch" {
  result=$(_w_resolve_branch_url "https://github.com/tmack/worktrees/tree/claude/pink-dolphins-7864b7")
  [ "$result" = "claude/pink-dolphins-7864b7" ]
}

@test "_w_resolve_branch_url: strips trailing slash" {
  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/feat/foo/")
  [ "$result" = "feat/foo" ]
}

@test "_w_resolve_branch_url: accepts http:// tree URL" {
  result=$(_w_resolve_branch_url "http://github.com/org/repo/tree/my-branch")
  [ "$result" = "my-branch" ]
}

@test "_w_resolve_branch_url: returns 1 for plain branch name" {
  run _w_resolve_branch_url "feat/login"
  [ "$status" -eq 1 ]
}

@test "_w_resolve_branch_url: returns 1 for PR URL" {
  run _w_resolve_branch_url "https://github.com/org/repo/pull/42"
  [ "$status" -eq 1 ]
}

@test "_w_resolve_branch_url: returns 1 for non-github URL" {
  run _w_resolve_branch_url "https://gitlab.com/org/repo/tree/main"
  [ "$status" -eq 1 ]
}

@test "_w_resolve_branch_url: returns 1 for tree URL without branch" {
  run _w_resolve_branch_url "https://github.com/org/repo/tree/"
  [ "$status" -eq 1 ]
}

# ── w add branch tree URL ─────────────────────────────────────────

@test "w add: branch tree URL creates worktree for extracted branch" {
  # Push a branch to origin so the worktree can be checked out
  git -C "$REPO" checkout -b tree-url-branch -q
  echo "x" > "$REPO/tree-url.txt"
  git -C "$REPO" add tree-url.txt
  git -C "$REPO" commit -qm "tree url branch"
  git -C "$REPO" push origin tree-url-branch -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D tree-url-branch -q

  cd "$REPO"
  run worktree add "https://github.com/org/repo/tree/tree-url-branch"
  [ "$status" -eq 0 ]
  [ -d "$WTS/tree-url-branch" ]
}

@test "w add: branch tree URL shows resolved message" {
  git -C "$REPO" checkout -b tree-url-msg -q
  git -C "$REPO" push origin tree-url-msg -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D tree-url-msg -q

  cd "$REPO"
  run worktree add "https://github.com/org/repo/tree/tree-url-msg"
  [[ "$output" == *"Resolved branch URL"* ]]
}

@test "w <tree-url>: shortcut resolves and creates worktree" {
  git -C "$REPO" checkout -b tree-shortcut -q
  git -C "$REPO" push origin tree-shortcut -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D tree-shortcut -q

  cd "$REPO"
  run worktree "https://github.com/org/repo/tree/tree-shortcut"
  [ "$status" -eq 0 ]
  [ -d "$WTS/tree-shortcut" ]
}

@test "w add: slash branch tree URL creates nested worktree" {
  git -C "$REPO" checkout -b feat/tree-nested -q
  git -C "$REPO" push origin feat/tree-nested -q
  git -C "$REPO" checkout main -q
  git -C "$REPO" branch -D feat/tree-nested -q

  cd "$REPO"
  worktree add "https://github.com/org/repo/tree/feat/tree-nested" 2>/dev/null
  [ -d "$WTS/feat/tree-nested" ]
}

# ── w add --help updated content ──────────────────────────────────

@test "w add --help: mentions github-pr-url" {
  cd "$TEST_DIR"
  run worktree add --help
  [[ "$output" == *"github-pr-url"* ]]
}

@test "w add --help: setup commands need the opt-in and are not said to run automatically" {
  cd "$TEST_DIR"
  run worktree add --help
  [[ "$output" == *"ONLY when WORKTREE_ALLOW_REPO_COMMANDS=1"* ]]
  [[ "$output" != *"run automatically after creation"* ]]
}

@test "w add --help: mentions github-branch-url" {
  cd "$TEST_DIR"
  run worktree add --help
  [[ "$output" == *"github-branch-url"* ]]
}

@test "w add --help: shows examples section" {
  cd "$TEST_DIR"
  run worktree add --help
  [[ "$output" == *"Examples:"* ]]
}

# ── _w_load_config temp dirs ───────────────────────────────────────

# ── Background processes ─────────────────────────────────────────
#
# A test that kills a running worktree leaves its subshells behind: killing a
# shell does not kill the subshells and commands it started (there is no job
# control, so no process group of their own to signal). Such an orphan keeps
# running after the test, holds whatever fds it inherited and, if one of them
# is bats' output, keeps bats (and make, and a CI job) from ever finishing.
#
# _bg_start CMD...: run CMD in the background with stdin, stdout and stderr on
# /dev/null and every other fd up to 9 closed (bats' fd 3 and the files and
# pipes it keeps on 4-9), and record its pid in BG_PID and for teardown.
# _bg_tree PID: PID and all its descendants (ps -A -o pid= -o ppid=, POSIX).
# _bg_stop [PID...]: TERM the given pids (default: every tree _bg_start began,
# as seen now), wait for them to exit (zombies count as gone), KILL what is
# left after ~10s, and reap the direct children. Ends with none of them alive.

_BG_PIDS=""

_bg_start() {
  "$@" </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
  BG_PID=$!
  _BG_PIDS="$_BG_PIDS $BG_PID"
}

_bg_tree() {
  ps -A -o pid= -o ppid= | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      todo = root; out = ""
      while (todo != "") {
        n = split(todo, a, " "); todo = ""
        for (i = 1; i <= n; i++) { out = out " " a[i]; todo = todo " " kids[a[i]] }
        sub(/^ +/, "", todo)
      }
      print out
    }'
}

_bg_stop() {
  local pids="$*" p alive n=0
  if [ -z "$pids" ]; then
    for p in $_BG_PIDS; do pids="$pids $(_bg_tree "$p")"; done
  fi
  # shellcheck disable=SC2086  # split on purpose: pids is a space-separated list
  [ -z "${pids// /}" ] || kill -TERM $pids 2>/dev/null || true
  while :; do
    alive=""
    for p in $pids; do
      case "$(ps -o stat= -p "$p" 2>/dev/null)" in
        ""|Z*) ;;                    # gone, or a zombie waiting to be reaped
        *) alive="$alive $p" ;;
      esac
    done
    [ -z "$alive" ] && break
    if [ "$n" -ge 100 ]; then
      # shellcheck disable=SC2086  # split on purpose: alive is a space-separated list
      kill -KILL $alive 2>/dev/null || true
      sleep 0.1
      break
    fi
    sleep 0.1; n=$((n + 1))
  done
  for p in $_BG_PIDS; do wait "$p" 2>/dev/null || true; done
  _BG_PIDS=""
  return 0
}

# Point TMPDIR at a private, empty dir so w-cfg.* dirs can be counted.
_private_tmpdir() {
  mkdir -p "$TEST_DIR/tmp"
  export TMPDIR="$TEST_DIR/tmp"
}

_cfg_dir_count() {
  find "$TMPDIR" -maxdepth 1 -name 'w-cfg.*' | wc -l | tr -d ' '
}

@test "w-cfg: _w_load_config leaves no temp dir for a missing config" {
  _private_tmpdir
  _w_load_config "$TEST_DIR/nope.toml" anything || true
  [ "$(_cfg_dir_count)" = "0" ]
  [ -z "$W_CFG_PROFILE" ]
}

@test "w-cfg: _w_load_config leaves no temp dir when no profile matches" {
  _private_tmpdir
  printf '[profile.fe]\nbranches = "fe/*"\n' > "$TEST_DIR/test.toml"
  local rc=0
  _w_load_config "$TEST_DIR/test.toml" be/x || rc=$?
  [ "$rc" -eq 1 ]
  [ "$(_cfg_dir_count)" = "0" ]
  [ -z "$W_CFG_PROFILE" ]
}

@test "w-cfg: a successful _w_load_config creates no temp dir or file" {
  _private_tmpdir
  printf '[profile.default]\nbranches = "*"\n\n[[profile.default.windows]]\nname = "a"\n' > "$TEST_DIR/test.toml"
  _w_load_config "$TEST_DIR/test.toml" anything
  [ "$W_CFG_PROFILE" = "default" ]
  [ "$W_CFG_WIN_COUNT" = "1" ]
  [ "$(_cfg_dir_count)" = "0" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "w-cfg: _w_load_config killed mid-parse leaves no temp dir" {
  _private_tmpdir
  # big enough that parsing is still far from done when the kill lands
  { printf '[profile.default]\nbranches = "*"\n'
    awk 'BEGIN { for (i = 0; i < 50000; i++) print "k" i " = \"v\"" }'
  } > "$TEST_DIR/big.toml"
  # The parser announces that it has started (its first _w_trim call touches
  # a marker); the test waits for that, not for a fixed time, so it kills the
  # shell mid-parse on a fast machine as well as a slow one.
  _bg_start $SCRIPT_SH -c '. "$1"; mark="$3"
    _w_trim() {
      [ -e "$mark" ] || : > "$mark"
      set -- "${1#"${1%%[! 	]*}"}"
      printf "%s" "${1%"${1##*[! 	]}"}"
    }
    _w_load_config "$2" anything' sh "$REPO_ROOT/w.sh" "$TEST_DIR/big.toml" "$TEST_DIR/parsing"
  local pid=$BG_PID tree n=0
  while [ ! -e "$TEST_DIR/parsing" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$TEST_DIR/parsing" ]
  kill -0 "$pid"                  # 50000 lines to go: the kill lands mid-parse
  tree=$(_bg_tree "$pid")
  kill -TERM "$pid"
  wait "$pid" || true
  _bg_stop $tree                  # and whatever the killed shell left running
  [ "$(_cfg_dir_count)" = "0" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "w-cfg: w add, w dev and their error paths leave no temp dirs" {
  _private_tmpdir
  _write_dev_toml
  printf '\n[[profile.default.setup]]\nrun = "true"\n' >> "$REPO/.worktree.toml"
  _fake_tmux
  cd "$REPO"

  # normal: add (dep-dir lookup + setup) and dev
  worktree add cfg-normal >/dev/null 2>&1
  [ -d "$WTS/cfg-normal" ]
  [ "$(_cfg_dir_count)" = "0" ]
  cd "$WTS/cfg-normal"
  PATH="$TEST_DIR/bin:$PATH" worktree dev >/dev/null 2>&1
  [ "$(_cfg_dir_count)" = "0" ]

  # error: an allowed pre command fails and dev aborts
  printf '[profile.default]\nbranches = "*"\n\n[[profile.default.pre]]\nrun = "false"\n' > "$REPO/.worktree.toml"
  export WORKTREE_ALLOW_REPO_COMMANDS=1
  PATH="$TEST_DIR/bin:$PATH" run worktree dev
  unset WORKTREE_ALLOW_REPO_COMMANDS
  [ "$status" -eq 1 ]
  [[ "$output" == *"aborting session"* ]]
  [ "$(_cfg_dir_count)" = "0" ]

  # error: no profile matches the branch
  printf '[profile.fe]\nbranches = "fe/*"\n' > "$REPO/.worktree.toml"
  cd "$REPO"
  worktree add cfg-nomatch >/dev/null 2>&1
  cd "$WTS/cfg-nomatch"
  run worktree dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"no matching profile"* ]]
  [ "$(_cfg_dir_count)" = "0" ]

  # missing config
  rm "$REPO/.worktree.toml"
  cd "$REPO"
  worktree add cfg-missing >/dev/null 2>&1
  [ -d "$WTS/cfg-missing" ]
  [ "$(_cfg_dir_count)" = "0" ]
  [ -z "${W_CFG_PROFILE:-}" ]
}

# ── worktree's cd result file ──────────────────────────────────────
#
# w.sh passes the directory to cd into out of its subshell through a w-cd.*
# temp file, which used to stay in $TMPDIR when worktree was killed mid-run.

_cd_file_count() {
  find "$TMPDIR" -maxdepth 1 -name 'w-cd.*' | wc -l | tr -d ' '
}

@test "w-cd: worktree leaves no w-cd file after a cd or a failure" {
  _private_tmpdir
  cd "$REPO"
  worktree add cdfile >/dev/null 2>&1
  [ "$(pwd -P)" = "$WTS/cdfile" ]
  cd "$REPO"
  worktree cd cdfile >/dev/null 2>&1
  [ "$(pwd -P)" = "$WTS/cdfile" ]
  run worktree cd no-such-branch
  [ "$status" -eq 1 ]
  [ "$(_cd_file_count)" = "0" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "w-cd: worktree keeps the caller's traps and its fds 8 and 9" {
  _private_tmpdir
  cd "$REPO"
  worktree add cdfds >/dev/null 2>&1
  run $W_SH -c '
    . "$1"; cd "$2" || exit 1
    trap "echo user-trap" USR1
    before=$(trap)
    exec 8>"$3/fd8" 9>"$3/fd9"
    worktree cd cdfds || exit 1
    [ "$(trap)" = "$before" ] || { echo "traps changed: $(trap)"; exit 1; }
    echo eight >&8; echo nine >&9
    pwd -P' sh "$REPO_ROOT/w.sh" "$REPO" "$TEST_DIR"
  [ "$status" -eq 0 ]
  [ "$output" = "$WTS/cdfds" ]
  [ "$(cat "$TEST_DIR/fd8")" = "eight" ]
  [ "$(cat "$TEST_DIR/fd9")" = "nine" ]
  [ "$(_cd_file_count)" = "0" ]
}

@test "w-cd: worktree works under set -C (noclobber) and leaves no w-cd file" {
  _private_tmpdir
  cd "$REPO"
  worktree add noclob >/dev/null 2>&1
  run $W_SH -c '
    . "$1"; set -C; cd "$2" || exit 1
    worktree cd noclob || exit 1
    pwd -P' sh "$REPO_ROOT/w.sh" "$REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "$WTS/noclob" ]
  [ "$(_cd_file_count)" = "0" ]
}

@test "w-cd: worktree killed with TERM mid-run leaves no w-cd file" {
  _private_tmpdir
  # A setup command that signals it has started, then waits. It never waits
  # for long: it stops once TEST_DIR is gone (teardown) or after 120s, so even
  # an orphan that escaped _bg_stop cannot run on forever.
  cat > "$REPO/.worktree.toml" <<TOML
[profile.default]
branches = "*"

[[profile.default.setup]]
run = "touch '$TEST_DIR/started'; n=0; while [ -d '$TEST_DIR' ] && [ \$n -lt 120 ]; do sleep 1; n=\$((n + 1)); done"
TOML
  _bg_start env WORKTREE_ALLOW_REPO_COMMANDS=1 $W_SH -c '. "$1"; cd "$2" && worktree add killed' sh \
    "$REPO_ROOT/w.sh" "$REPO"
  local pid=$BG_PID n=0 tree
  while [ ! -e "$TEST_DIR/started" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$TEST_DIR/started" ]
  kill -0 "$pid"                    # still running: the kill lands mid-run
  tree=$(_bg_tree "$pid")
  kill -TERM "$pid"
  wait "$pid" || true
  # The killed shell's subshells (worktree's, the setup command's and its
  # sleep) are orphans now: stop them and wait until they are gone.
  _bg_stop $tree
  [ "$(_cd_file_count)" = "0" ]
}

# ── TOML config parser ─────────────────────────────────────────────

@test "_w_load_config: matches fe/* to frontend profile" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.frontend]
branches = "fe/*, frontend/*"

[[profile.frontend.setup]]
run = "echo fe"

[profile.default]
branches = "*"

[[profile.default.setup]]
run = "echo default"
TOML
  _w_load_config "$TEST_DIR/test.toml" "fe/my-feature"
  profile=$W_CFG_PROFILE
  setup=$(_w_cfg_nth "$W_CFG_SETUP" 1)
  [ "$profile" = "frontend" ]
  [ "$setup" = "echo fe" ]
}

@test "_w_load_config: falls back to default profile" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"

[[profile.frontend.setup]]
run = "echo fe"

[profile.default]
branches = "*"

[[profile.default.setup]]
run = "echo default"
TOML
  _w_load_config "$TEST_DIR/test.toml" "random-branch"
  profile=$W_CFG_PROFILE
  setup=$(_w_cfg_nth "$W_CFG_SETUP" 1)
  [ "$profile" = "default" ]
  [ "$setup" = "echo default" ]
}

@test "_w_load_config: first matching profile wins" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.specific]
branches = "fe/auth*"

[[profile.specific.setup]]
run = "echo specific"

[profile.broad]
branches = "fe/*"

[[profile.broad.setup]]
run = "echo broad"
TOML
  _w_load_config "$TEST_DIR/test.toml" "fe/auth-fix"
  profile=$W_CFG_PROFILE
  [ "$profile" = "specific" ]
}

@test "_w_load_config: returns 1 when no match and no default" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"

[[profile.frontend.setup]]
run = "echo fe"
TOML
  run _w_load_config "$TEST_DIR/test.toml" "random-branch"
  [ "$status" -eq 1 ]
}

@test "_w_load_config: returns 1 for missing file" {
  run _w_load_config "/nonexistent/.worktree.toml" "anything"
  [ "$status" -eq 1 ]
}

@test "_w_load_config: strips comments and whitespace" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
# comment
base_branch = "develop"  # inline

[profile.default]
branches = "*"

[[profile.default.setup]]
run = "echo hello"
TOML
  _w_load_config "$TEST_DIR/test.toml" "anything"
  profile=$W_CFG_PROFILE
  setup=$(_w_cfg_nth "$W_CFG_SETUP" 1)
  [ "$profile" = "default" ]
  [ "$setup" = "echo hello" ]
}

# ── dependency bootstrap ───────────────────────────────────────────

@test "w add: clones node_modules into the new worktree" {
  mkdir -p "$REPO/node_modules/pkg"
  echo "module.exports = 1" > "$REPO/node_modules/pkg/index.js"
  cd "$REPO"
  worktree add deps-basic 2>/dev/null
  [ -f "$WTS/deps-basic/node_modules/pkg/index.js" ]
}

@test "w add: clones a nested dep dir at its relative path" {
  mkdir -p "$REPO/frontend/node_modules/pkg"
  echo "x" > "$REPO/frontend/node_modules/pkg/index.js"
  cd "$REPO"
  worktree add deps-nested 2>/dev/null
  [ -f "$WTS/deps-nested/frontend/node_modules/pkg/index.js" ]
}

@test "w add: WORKTREE_NO_DEP_BOOTSTRAP=1 skips the clone" {
  mkdir -p "$REPO/node_modules/pkg"
  echo "x" > "$REPO/node_modules/pkg/index.js"
  ( export WORKTREE_NO_DEP_BOOTSTRAP=1; cd "$REPO"; worktree add deps-off 2>/dev/null )
  [ ! -d "$WTS/deps-off/node_modules" ]
}

@test "w add: WORKTREE_DEP_DIRS overrides the dir list" {
  mkdir -p "$REPO/.venv/bin"
  echo "x" > "$REPO/.venv/bin/activate"
  # node_modules present but NOT in the override list — must be skipped
  mkdir -p "$REPO/node_modules"
  echo "x" > "$REPO/node_modules/marker"
  ( export WORKTREE_DEP_DIRS=".venv"; cd "$REPO"; worktree add deps-override 2>/dev/null )
  [ -f "$WTS/deps-override/.venv/bin/activate" ]
  [ ! -d "$WTS/deps-override/node_modules" ]
}

@test "_w_bootstrap_deps: does not clobber a dep dir already in the worktree" {
  mkdir -p "$REPO/vendor"
  echo "fresh" > "$REPO/vendor/lib"
  dest="$TEST_DIR/preexist"
  mkdir -p "$dest/vendor"
  echo "PREEXISTING" > "$dest/vendor/lib"
  _w_bootstrap_deps "$REPO" "$dest"
  [ "$(cat "$dest/vendor/lib")" = "PREEXISTING" ]
}

@test "_w_bootstrap_deps: bare repo is a no-op" {
  dest="$TEST_DIR/from-bare"
  mkdir -p "$dest"
  _w_bootstrap_deps "$TEST_DIR/remote.git" "$dest"
  [ -z "$(ls -A "$dest")" ]
}

@test "_w_resolve_dep_dirs: top-level replaces defaults, profile extends it" {
  cat > "$REPO/.worktree.toml" <<'TOML'
dep_dirs = "shared_vendor"

[profile.frontend]
branches = "fe/*"
dep_dirs = "frontend/node_modules"
TOML
  result=$(_w_resolve_dep_dirs "$REPO" "fe/x")
  [ "$result" = "shared_vendor frontend/node_modules" ]
}

@test "_w_resolve_dep_dirs: unmatched branch gets the top-level base only" {
  cat > "$REPO/.worktree.toml" <<'TOML'
dep_dirs = "shared_vendor"

[profile.frontend]
branches = "fe/*"
dep_dirs = "frontend/node_modules"

[profile.default]
branches = "*"
TOML
  result=$(_w_resolve_dep_dirs "$REPO" "random-branch")
  [ "$result" = "shared_vendor" ]
}

@test "_w_resolve_dep_dirs: without a top-level, profile extends the built-in defaults" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"
dep_dirs = "frontend/node_modules"
TOML
  result=$(_w_resolve_dep_dirs "$REPO" "fe/x")
  [ "$result" = "node_modules vendor frontend/node_modules" ]
}

@test "_w_resolve_dep_dirs: WORKTREE_DEP_DIRS replaces toml + defaults" {
  printf 'dep_dirs = "shared_vendor"\n' > "$REPO/.worktree.toml"
  run env WORKTREE_DEP_DIRS="only_this" $W_SH -c ". '$REPO_ROOT/w.sh'; _w_resolve_dep_dirs '$REPO' main"
  [ "$output" = "only_this" ]
}

@test "w add: top-level dep_dirs replaces built-ins; profile extends the clone" {
  cat > "$REPO/.worktree.toml" <<'TOML'
dep_dirs = "shared_vendor"

[profile.default]
branches = "*"
dep_dirs = "extra_pkgs"
TOML
  mkdir -p "$REPO/node_modules" "$REPO/shared_vendor" "$REPO/extra_pkgs"
  echo x > "$REPO/node_modules/m"
  echo x > "$REPO/shared_vendor/m"
  echo x > "$REPO/extra_pkgs/m"
  cd "$REPO"
  worktree add toml-e2e 2>/dev/null
  [ ! -d "$WTS/toml-e2e/node_modules" ]   # built-in replaced by top-level
  [ -d "$WTS/toml-e2e/shared_vendor" ]    # top-level base
  [ -d "$WTS/toml-e2e/extra_pkgs" ]       # profile extends
}

@test "_w_load_config: windows between other tables keep their own fields" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.other]
branches = "x/*"

[[profile.other.windows]]
name = "not-mine"

[profile.default]
branches = "*"
session = "first"
session = "second"

[[profile.default.windows]]
name = "one"
run = "echo 1"

[[profile.default.pre]]
run = "echo pre"

[[profile.default.windows]]
dir = "sub"

[[profile.other.windows]]
name = "not-mine-either"

[[profile.default.windows]]
name = "three"
TOML
  _w_load_config "$TEST_DIR/test.toml" "anything"
  [ "$W_CFG_PROFILE" = "default" ]
  [ "$(_w_cfg_get session)" = "first" ]
  [ -z "$(_w_cfg_get nope)" ]
  [ "$W_CFG_WIN_COUNT" = "3" ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_NAMES" 1)" = "one" ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_CMDS" 1)" = "echo 1" ]
  [ -z "$(_w_cfg_nth "$W_CFG_WIN_NAMES" 2)" ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_DIRS" 2)" = "sub" ]
  [ -z "$(_w_cfg_nth "$W_CFG_WIN_CMDS" 2)" ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_NAMES" 3)" = "three" ]
  [ "$W_CFG_PRE" = "echo pre
" ]
}

@test "_w_load_config: window name, dir and run keep backslashes verbatim" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.windows]]
name = "a\tb\\c"
dir = "d\ne"
run = "printf %s a\tb\\c"
TOML
  _w_load_config "$TEST_DIR/test.toml" anything
  [ "$(_w_cfg_nth "$W_CFG_WIN_NAMES" 1)" = 'a\tb\\c' ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_DIRS" 1)" = 'd\ne' ]
  [ "$(_w_cfg_nth "$W_CFG_WIN_CMDS" 1)" = 'printf %s a\tb\\c' ]
}

@test "_w_load_config: parses session override and window fields" {
  cat > "$TEST_DIR/test.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"
session = "my-session"

[[profile.frontend.windows]]
name = "proxy"
dir = "src/tsx"
run = "npm run proxy"

[[profile.frontend.windows]]
name = "fe"
run = "make run-fe"
TOML
  _w_load_config "$TEST_DIR/test.toml" "fe/thing"
  session=$(_w_cfg_get session)
  win1=$(_w_cfg_nth "$W_CFG_WIN_NAMES" 1)
  win1_dir=$(_w_cfg_nth "$W_CFG_WIN_DIRS" 1)
  win2=$(_w_cfg_nth "$W_CFG_WIN_NAMES" 2)
  [ "$session" = "my-session" ]
  [ "$win1" = "proxy" ]
  [ "$win1_dir" = "src/tsx" ]
  [ "$win2" = "fe" ]
}

# ── w sync ─────────────────────────────────────────────────────────

# Free `main` in $REPO, give it its own worktree, then push a new commit
# to the throwaway remote from a second clone so the worktree is one behind.
# Independent of init.defaultBranch; fails loudly if the remote did not move.
_sync_fixture() {
  local before after
  before=$(git -C "$TEST_DIR/remote.git" rev-parse refs/heads/main)
  git -C "$REPO" checkout --detach -q
  mkdir -p "$WTS"
  git -C "$REPO" worktree add "$WTS/main" main -q
  git clone -b main "$TEST_DIR/remote.git" "$TEST_DIR/pusher" -q
  echo "moved" > "$TEST_DIR/pusher/moved.txt"
  git -C "$TEST_DIR/pusher" add moved.txt
  git -C "$TEST_DIR/pusher" commit -qm "remote moved"
  git -C "$TEST_DIR/pusher" push -q origin main
  after=$(git -C "$TEST_DIR/remote.git" rev-parse refs/heads/main)
  [ "$before" != "$after" ]
  [ "$after" = "$(git -C "$TEST_DIR/pusher" rev-parse HEAD)" ]
}

# Same as the fixture, but the remote is NOT moved: main worktree is current.
_sync_fixture_unmoved() {
  git -C "$REPO" checkout --detach -q
  mkdir -p "$WTS"
  git -C "$REPO" worktree add "$WTS/main" main -q
}

@test "w sync: fast-forwards a clean main worktree" {
  _sync_fixture
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [ -f "$WTS/main/moved.txt" ]
  [ "$(git -C "$WTS/main" rev-parse HEAD)" = "$(git -C "$TEST_DIR/pusher" rev-parse HEAD)" ]
}

@test "w sync: already current is a no-op success" {
  _sync_fixture
  _w_sync "$REPO" "$WTS" >/dev/null
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
}

@test "w sync: dirty main behind origin is refused, never stashed" {
  _sync_fixture
  echo "scribble" >> "$WTS/main/README.md"
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [ ! -f "$WTS/main/moved.txt" ]
  grep -q scribble "$WTS/main/README.md"
  [ -z "$(git -C "$WTS/main" stash list)" ]
}

@test "w sync: untracked-only dirty main behind origin is refused, file kept" {
  _sync_fixture
  echo "scratch" > "$WTS/main/untracked.txt"
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [ ! -f "$WTS/main/moved.txt" ]
  [ -f "$WTS/main/untracked.txt" ]
  [ -z "$(git -C "$WTS/main" stash list)" ]
}

# The default branch is checked out in the main repository itself (an ordinary
# clone): sync must leave that working tree alone, clean or dirty.
_sync_fixture_main_checkout() {
  git clone -b main "$TEST_DIR/remote.git" "$TEST_DIR/pusher" -q
  echo "moved" > "$TEST_DIR/pusher/moved.txt"
  git -C "$TEST_DIR/pusher" add moved.txt
  git -C "$TEST_DIR/pusher" commit -qm "remote moved"
  git -C "$TEST_DIR/pusher" push -q origin main
  [ "$(git -C "$REPO" symbolic-ref --short HEAD)" = "main" ]
}

@test "w sync: dirty main checkout (the repo itself) is not touched" {
  _sync_fixture_main_checkout
  echo "scribble" >> "$REPO/README.md"
  echo "scratch" > "$REPO/untracked.txt"
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched only, not updated"* ]]
  [[ "$output" == *"git -C \"$REPO\" merge --ff-only origin/main"* ]]
  [ ! -f "$REPO/moved.txt" ]
  grep -q scribble "$REPO/README.md"
  [ -f "$REPO/untracked.txt" ]
  [ -z "$(git -C "$REPO" stash list)" ]
}

@test "w sync: clean main checkout behind origin is fetched but not fast-forwarded" {
  _sync_fixture_main_checkout
  local head_before
  head_before=$(git -C "$REPO" rev-parse HEAD)
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched only, not updated"* ]]
  [ ! -f "$REPO/moved.txt" ]
  [ "$(git -C "$REPO" rev-parse HEAD)" = "$head_before" ]
  # origin/main did advance, so the printed command would work
  [ "$(git -C "$REPO" rev-parse origin/main)" = "$(git -C "$TEST_DIR/pusher" rev-parse HEAD)" ]
}

@test "w sync: default branch in a worktree outside <repo>-worktrees is fetched only" {
  git -C "$REPO" checkout --detach -q
  git -C "$REPO" worktree add "$TEST_DIR/elsewhere" main -q
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked out outside <repo>-worktrees/"* ]]
  [[ "$output" != *"in the main repository"* ]]
}

@test "w sync: recovery hint quotes a worktree path containing a space" {
  local spaced="$TEST_DIR/sp ace"
  git -C "$REPO" checkout --detach -q
  mkdir -p "$spaced"
  git -C "$REPO" worktree add "$spaced/main" main -q
  echo local > "$spaced/main/local.txt"
  git -C "$spaced/main" add local.txt
  git -C "$spaced/main" commit -qm local
  run _w_sync "$REPO" "$spaced"
  [ "$status" -eq 2 ]
  [[ "$output" == *"git -C \"$spaced/main\" branch <branch> && git -C \"$spaced/main\" reset --keep origin/main"* ]]
}

@test "w sync: dirty but already current is left untouched, no stash" {
  _sync_fixture_unmoved
  echo "scribble" >> "$WTS/main/README.md"
  echo "scratch" > "$WTS/main/untracked.txt"
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [ -f "$WTS/main/untracked.txt" ]
  grep -q scribble "$WTS/main/README.md"
  [ -z "$(git -C "$WTS/main" stash list)" ]
}

@test "w sync: main purely ahead of origin is refused and untouched" {
  _sync_fixture_unmoved
  echo "local" > "$WTS/main/local.txt"
  git -C "$WTS/main" add local.txt
  git -C "$WTS/main" commit -qm "stray local commit"
  before=$(git -C "$WTS/main" rev-parse HEAD)
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [[ "$output" == *"origin/main"* ]]
  [ "$(git -C "$WTS/main" rev-parse HEAD)" = "$before" ]
  [ -f "$WTS/main/local.txt" ]
}

@test "w sync: main diverged from origin is refused and untouched" {
  _sync_fixture
  echo "local" > "$WTS/main/local.txt"
  git -C "$WTS/main" add local.txt
  git -C "$WTS/main" commit -qm "stray local commit"
  before=$(git -C "$WTS/main" rev-parse HEAD)
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [ "$(git -C "$WTS/main" rev-parse HEAD)" = "$before" ]
  [ ! -f "$WTS/main/moved.txt" ]
}

@test "w sync: ignored file that would be overwritten is preserved" {
  git -C "$REPO" checkout --detach -q
  mkdir -p "$WTS"
  git -C "$REPO" worktree add "$WTS/main" main -q
  echo "moved.txt" > "$REPO/.git/info/exclude"
  echo "precious" > "$WTS/main/moved.txt"
  git clone -b main "$TEST_DIR/remote.git" "$TEST_DIR/pusher" -q
  echo "moved" > "$TEST_DIR/pusher/moved.txt"
  git -C "$TEST_DIR/pusher" add moved.txt
  git -C "$TEST_DIR/pusher" commit -qm "remote moved"
  git -C "$TEST_DIR/pusher" push -q origin main
  [ "$(git -C "$TEST_DIR/remote.git" rev-parse refs/heads/main)" = "$(git -C "$TEST_DIR/pusher" rev-parse HEAD)" ]
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [ "$(cat "$WTS/main/moved.txt")" = "precious" ]
}

@test "w sync: main worktree on another branch is not touched" {
  _sync_fixture
  git -C "$WTS/main" checkout -b other -q
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [ ! -f "$WTS/main/moved.txt" ]
}

@test "w sync: no default-branch worktree only fetches" {
  git -C "$REPO" checkout --detach -q
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched only"* ]]
}

@test "w sync: missing origin/<default> after fetch exits 2" {
  _sync_fixture_unmoved
  git -C "$TEST_DIR/remote.git" branch -m main trunk
  git -C "$TEST_DIR/remote.git" symbolic-ref HEAD refs/heads/trunk
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 2 ]
  [[ "$output" == *"does not exist after fetch"* ]]
}

@test "w sync: fetch failure exits 1" {
  _sync_fixture
  git -C "$REPO" remote set-url origin "$TEST_DIR/does-not-exist.git"
  run _w_sync "$REPO" "$WTS"
  [ "$status" -eq 1 ]
  [ ! -f "$WTS/main/moved.txt" ]
}

@test "w sync: dispatcher reaches _w_sync from the main repo" {
  git -C "$REPO" checkout --detach -q
  cd "$REPO"
  run worktree sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetched only"* ]]
}

@test "w sync: dispatcher -h prints usage" {
  cd "$REPO"
  run worktree sync -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: w sync"* ]]
}

@test "w sync: -h works outside a repository" {
  cd "$TEST_DIR"
  run worktree sync -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: w sync"* ]]
}

@test "w sync: dispatcher outside a repo fails" {
  cd "$TEST_DIR"
  run worktree sync
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not in a git repository"* ]]
}

@test "w sync: dispatcher rejects extra args" {
  cd "$REPO"
  run worktree sync bogus
  [ "$status" -eq 1 ]
}
