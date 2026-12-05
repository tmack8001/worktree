#!/usr/bin/env bats
# Test suite for w.sh (POSIX sh variant)
# Run: bats tests/test-w.bats
#      make test

setup_file() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd -P)"
  export REPO_ROOT

  # A PATH with every tool except gh and tmux, so "not installed" tests hold
  # even on machines where those live in /usr/bin.
  NOTOOLS_BIN="$BATS_FILE_TMPDIR/notools-bin"
  mkdir -p "$NOTOOLS_BIN"
  for d in /usr/bin /bin; do
    for f in "$d"/*; do
      n="${f##*/}"
      case "$n" in gh|tmux) continue ;; esac
      [ -e "$NOTOOLS_BIN/$n" ] || ln -s "$f" "$NOTOOLS_BIN/$n" 2>/dev/null
    done
  done
  export NOTOOLS_BIN
}

setup() {
  # Source in setup so every test subprocess has the functions available
  # shellcheck source=../w.sh
  source "$REPO_ROOT/w.sh"

  TEST_DIR="$(mktemp -d)"
  # Resolve symlinks (macOS /tmp -> /private/tmp) so path comparisons work
  TEST_DIR="$(cd "$TEST_DIR" && pwd -P)"
  export TEST_DIR

  git init --bare -b main "$TEST_DIR/remote.git" -q
  git clone       "$TEST_DIR/remote.git" "$TEST_DIR/repo" -q
  git -C "$TEST_DIR/repo" checkout -b main -q
  echo "init"   > "$TEST_DIR/repo/README.md"
  git -C "$TEST_DIR/repo" add README.md
  git -C "$TEST_DIR/repo" commit -qm "initial commit"
  git -C "$TEST_DIR/repo" push -u origin main -q
  git -C "$TEST_DIR/repo" remote set-head origin main

  export REPO="$TEST_DIR/repo"
  export WTS="$TEST_DIR/repo-worktrees"
}

teardown() {
  rm -rf "$TEST_DIR"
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

@test "w add: runs setup commands from .worktree.toml" {
  cat > "$REPO/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.setup]]
run = "touch .setup-marker"
TOML
  cd "$REPO"
  worktree add setup-test 2>/dev/null
  [ -f "$WTS/setup-test/.setup-marker" ]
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
  run bash -c "source '$REPO_ROOT/w.sh' && cd '$REPO' && worktree ls"
  [[ "$output" == *"▶"* ]]
}

# ── worktree rm ────────────────────────────────────────────────────

@test "w rm: removes worktree on correct confirmation" {
  cd "$REPO"
  worktree add rm-target 2>/dev/null
  cd "$REPO"
  echo "rm-target" | bash -c "source '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm rm-target" 2>/dev/null
  [ ! -d "$WTS/rm-target" ]
}

@test "w rm: aborts on wrong confirmation" {
  cd "$REPO"
  worktree add abort-branch 2>/dev/null
  cd "$REPO"
  run bash -c "echo 'wrong' | (source '$REPO_ROOT/w.sh' && cd '$REPO' && worktree rm abort-branch 2>&1)"
  [[ "$output" == *"Aborted"* ]]
  [ -d "$WTS/abort-branch" ]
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
  run bash -c "source '$REPO_ROOT/w.sh' && cd '$WTS/tmux-test' && PATH='$NOTOOLS_BIN' worktree dev 2>&1"
  [[ "$output" == *"tmux not installed"* ]]
}

# ── worktree outside a repo ────────────────────────────────────────

@test "w add: errors outside a git repo" {
  cd "$TEST_DIR"
  run worktree add test
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not in a git repository"* ]]
}

@test "w (bare): falls back gracefully outside a git repo" {
  run bash -c "source '$REPO_ROOT/w.sh' && cd '$TEST_DIR' && PATH='$NOTOOLS_BIN' worktree 2>&1"
  [[ "$output" != *"Not in a git repository"* ]]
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

@test "w help: shows usage" {
  run worktree help
  # strip ANSI escapes so the checks see plain text
  local plain
  plain=$(printf '%s' "$output" | sed $'s/\x1b\\[[0-9;]*m//g')
  [[ "$plain" == *"git worktree helper"* ]]
  [[ "$plain" == *"worktree dev"* ]]
  [[ "$plain" == *"worktree clone"* ]]
  [[ "$plain" == *"worktree sync"* ]]
  [[ "$plain" == *"worktree (aliases: w, wt)"* || "$plain" == *"aliases: w, wt"* ]]
}

@test "w add --help: shows subcommand help" {
  run worktree add --help
  [[ "$output" == *"Create a new worktree"* ]]
}

@test "w rm --help: shows subcommand help" {
  run worktree rm --help
  [[ "$output" == *"Remove a worktree"* ]]
}

@test "w dev --help: shows subcommand help" {
  run worktree dev --help
  [[ "$output" == *"Launch a tmux dev session"* ]]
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
  run bash -c "source '$REPO_ROOT/w.sh' && PATH='$NOTOOLS_BIN' _w_resolve_pr_url 'https://github.com/org/repo/pull/42' 2>&1"
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "_w_resolve_pr_url: normalizes /pulls/ to /pull/ in error message" {
  # gh is not available so we can only confirm the URL is normalised
  # before gh is called (visible in the error output)
  run bash -c "source '$REPO_ROOT/w.sh' && PATH='$NOTOOLS_BIN' _w_resolve_pr_url 'https://github.com/org/repo/pulls/42' 2>&1"
  # Returns non-zero (gh not found), but must NOT output /pulls/ in any
  # gh-related message — the URL was already normalised before that call
  [[ "$output" != *"/pulls/"* ]]
}

@test "_w_resolve_pr_url: accepts http:// PR URL" {
  run bash -c "source '$REPO_ROOT/w.sh' && PATH='$NOTOOLS_BIN' _w_resolve_pr_url 'http://github.com/org/repo/pull/1' 2>&1"
  # gh not installed, but we get the gh error (not "not a PR URL")
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "_w_resolve_pr_url: accepts trailing-slash URL" {
  run bash -c "source '$REPO_ROOT/w.sh' && PATH='$NOTOOLS_BIN' _w_resolve_pr_url 'https://github.com/org/repo/pull/42/' 2>&1"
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
  run bash -c "source '$REPO_ROOT/w.sh' && cd '$REPO' && PATH='$NOTOOLS_BIN' worktree add 'https://github.com/org/repo/pull/1' 2>&1"
  [[ "$output" == *"gh CLI not installed"* ]]
}

@test "w <pr-url>: PR URL shortcut without gh CLI prints error" {
  cd "$REPO"
  run bash -c "source '$REPO_ROOT/w.sh' && cd '$REPO' && PATH='$NOTOOLS_BIN' worktree 'https://github.com/org/repo/pull/1' 2>&1"
  [[ "$output" == *"gh CLI not installed"* ]]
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
  run worktree add --help
  [[ "$output" == *"github-pr-url"* ]]
}

@test "w add --help: mentions github-branch-url" {
  run worktree add --help
  [[ "$output" == *"github-branch-url"* ]]
}

@test "w add --help: shows examples section" {
  run worktree add --help
  [[ "$output" == *"Examples:"* ]]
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
  profile=$(head -1 "$W_CFG_DIR/profile")
  setup=$(head -1 "$W_CFG_DIR/setup_cmds")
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
  profile=$(head -1 "$W_CFG_DIR/profile")
  setup=$(head -1 "$W_CFG_DIR/setup_cmds")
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
  profile=$(head -1 "$W_CFG_DIR/profile")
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
  profile=$(head -1 "$W_CFG_DIR/profile")
  setup=$(head -1 "$W_CFG_DIR/setup_cmds")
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
  run env WORKTREE_DEP_DIRS="only_this" bash -c "source '$REPO_ROOT/w.sh'; _w_resolve_dep_dirs '$REPO' main"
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
  win1=$(sed -n '1p' "$W_CFG_DIR/window_names")
  win1_dir=$(sed -n '1p' "$W_CFG_DIR/window_dirs")
  win2=$(sed -n '2p' "$W_CFG_DIR/window_names")
  [ "$session" = "my-session" ]
  [ "$win1" = "proxy" ]
  [ "$win1_dir" = "src/tsx" ]
  [ "$win2" = "fe" ]
}

# ── cd failure is not ignored ──────────────────────────────────────

@test "w rm: does not remove the worktree when it cannot leave it" {
  cd "$REPO"
  worktree add rm-guard >/dev/null 2>&1
  cd "$WTS/rm-guard"
  cd() { return 1; }
  run _w_rm "$REPO" "$WTS" rm-guard <<< "rm-guard"
  unset -f cd
  [ -d "$WTS/rm-guard" ]
}

@test "w add: existing worktree that cannot be entered returns non-zero" {
  mkdir -p "$WTS/target"
  cd() { return 1; }
  run _w_add "$REPO" "$WTS" target
  unset -f cd
  [ "$status" -ne 0 ]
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
