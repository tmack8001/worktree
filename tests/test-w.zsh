#!/usr/bin/env zsh
# ── Test suite for w.zsh ──────────────────────────────────────────
#
# Creates throwaway git repos in a temp directory, sources w.zsh,
# and exercises each feature. Run with: zsh tests/test-w.zsh
#
# The `w` alias is set up automatically by sourcing w.zsh, so all
# test calls using `w` work without any changes here.
#
# Exit codes: 0 = all passed, 1 = failures

set -uo pipefail

# ── Helpers ────────────────────────────────────────────────────────

PASS=0
FAIL=0
ERRORS=()
RESULTS_FILE=""

_w_test_init() {
  RESULTS_FILE="$TEST_ROOT/.test-results"
  : > "$RESULTS_FILE"
}

pass() {
  (( PASS++ ))
  printf "  ✅ %s\n" "$1"
  echo "PASS" >> "$RESULTS_FILE"
}

fail() {
  (( FAIL++ ))
  ERRORS+=("$1")
  printf "  ❌ %s\n" "$1"
  echo "FAIL:$1" >> "$RESULTS_FILE"
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected: '$expected', got: '$actual')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (output missing: '$needle')"
  fi
}

assert_dir_exists() {
  local label="$1" dir="$2"
  if [[ -d "$dir" ]]; then
    pass "$label"
  else
    fail "$label (directory not found: $dir)"
  fi
}

assert_dir_not_exists() {
  local label="$1" dir="$2"
  if [[ ! -d "$dir" ]]; then
    pass "$label"
  else
    fail "$label (directory should not exist: $dir)"
  fi
}

assert_exit_code() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected exit $expected, got $actual)"
  fi
}

# ── Test environment setup ─────────────────────────────────────────

TEST_ROOT=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/w-test.XXXXXX")" && pwd -P)

# A PATH with every tool except gh and tmux, so "not installed" tests hold
# even on machines where those live in /usr/bin.
NOTOOLS_BIN="$TEST_ROOT/notools-bin"
mkdir -p "$NOTOOLS_BIN"
for _d in /usr/bin /bin; do
  for _f in "$_d"/*(N); do
    _n="${_f:t}"
    [[ "$_n" == (gh|tmux) ]] && continue
    [[ -e "$NOTOOLS_BIN/$_n" ]] || ln -s "$_f" "$NOTOOLS_BIN/$_n" 2>/dev/null
  done
done
SCRIPT_DIR="${0:A:h}"

# Source w.zsh from repo root (one level up from tests/)
source "$SCRIPT_DIR/../w.zsh"

# Init results tracking
RESULTS_FILE="$TEST_ROOT/.test-results"
: > "$RESULTS_FILE"

# Create a bare "remote" and a main repo clone
setup_repo() {
  local name="${1:-test-repo}"
  local bare_dir="$TEST_ROOT/${name}-bare.git"
  local repo_dir="$TEST_ROOT/$name"

  git init --bare "$bare_dir" >/dev/null 2>&1
  git clone "$bare_dir" "$repo_dir" >/dev/null 2>&1

  # Create initial commit on main
  (
    cd "$repo_dir"
    git checkout -b main >/dev/null 2>&1
    echo "init" > README.md
    git add README.md
    git commit -m "initial commit" >/dev/null 2>&1
    git push -u origin main >/dev/null 2>&1
    # Set origin HEAD so _w_base_branch can detect it
    git remote set-head origin main >/dev/null 2>&1
  )

  echo "$repo_dir"
}

cleanup() {
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

# ── Test groups ────────────────────────────────────────────────────

test_repo_info() {
  echo "── _w_repo_info ──"
  local repo
  repo=$(setup_repo "repo-info-test")

  # From main repo
  (
    cd "$repo"
    local W_MAIN_REPO W_WORKTREES_DIR
    _w_repo_info
    local resolved_repo=$(cd "$repo" && pwd -P)
    assert_eq "resolves main repo" "$resolved_repo" "$W_MAIN_REPO"
    assert_eq "worktrees dir" "${resolved_repo:h}/repo-info-test-worktrees" "$W_WORKTREES_DIR"
  )

  # From inside a worktree
  (
    cd "$repo"
    git worktree add "$TEST_ROOT/repo-info-test-worktrees/wt-probe" -b wt-probe >/dev/null 2>&1
    cd "$TEST_ROOT/repo-info-test-worktrees/wt-probe"
    local W_MAIN_REPO W_WORKTREES_DIR
    _w_repo_info
    local resolved_repo=$(cd "$repo" && pwd -P)
    assert_eq "resolves main repo from worktree" "$resolved_repo" "$W_MAIN_REPO"
  )
}

test_base_branch() {
  echo "── _w_base_branch ──"

  # With .worktree.toml base_branch
  local repo
  repo=$(setup_repo "base-branch-toml")
  cat > "$repo/.worktree.toml" <<'TOML'
base_branch = "develop"

[profile.default]
branches = "*"
TOML
  local result
  result=$(_w_base_branch "$repo")
  assert_eq "reads base_branch from toml" "develop" "$result"

  # Without toml, falls back to origin HEAD
  local repo2
  repo2=$(setup_repo "base-branch-origin")
  result=$(_w_base_branch "$repo2")
  assert_eq "falls back to origin HEAD (main)" "main" "$result"

  # With toml but no base_branch, falls back to origin HEAD
  local repo3
  repo3=$(setup_repo "base-branch-no-key")
  cat > "$repo3/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"
TOML
  result=$(_w_base_branch "$repo3")
  assert_eq "no base_branch key falls back to origin" "main" "$result"
}

test_add_new_branch() {
  echo "── w add (new branch) ──"
  local repo
  repo=$(setup_repo "add-new")

  (
    cd "$repo"
    local output
    output=$(w add test-feature 2>&1)
    assert_contains "prints creating message" "$output" "Creating worktree"
    assert_dir_exists "worktree created" "$TEST_ROOT/add-new-worktrees/test-feature"

    local base_commit wt_commit
    base_commit=$(git -C "$repo" rev-parse main)
    wt_commit=$(git -C "$TEST_ROOT/add-new-worktrees/test-feature" rev-parse HEAD)
    assert_eq "new branch based on main" "$base_commit" "$wt_commit"
  )
}

test_add_existing_branch() {
  echo "── w add (existing branch) ──"
  local repo
  repo=$(setup_repo "add-existing")

  (
    cd "$repo"
    git checkout -b existing-branch >/dev/null 2>&1
    echo "change" >> README.md
    git add README.md
    git commit -m "on existing" >/dev/null 2>&1
    git checkout main >/dev/null 2>&1

    w add existing-branch >/dev/null 2>&1
    assert_dir_exists "worktree for existing branch" "$TEST_ROOT/add-existing-worktrees/existing-branch"
  )
}

test_add_already_exists() {
  echo "── w add (worktree already exists) ──"
  local repo
  repo=$(setup_repo "add-dup")

  (
    cd "$repo"
    w add dup-branch >/dev/null 2>&1
    local output
    output=$(w add dup-branch 2>&1)
    assert_contains "says already exists" "$output" "Already exists"
  )
}

test_add_no_branch() {
  echo "── w add (no branch given) ──"
  local repo
  repo=$(setup_repo "add-nobranch")

  (
    cd "$repo"
    local output
    output=$(w add "" 2>&1)
    assert_contains "shows usage" "$output" "usage:"
  )
}

test_cd() {
  echo "── w cd ──"
  local repo
  repo=$(setup_repo "cd-test")

  (
    cd "$repo"
    w add cd-target >/dev/null 2>&1
    cd "$repo"  # go back

    w cd cd-target
    local resolved_wt=$(cd "$TEST_ROOT/cd-test-worktrees/cd-target" && pwd -P)
    assert_eq "cd into worktree" "$resolved_wt" "$(pwd -P)"
  )

  # cd to nonexistent
  (
    cd "$repo"
    local output
    output=$(w cd nonexistent 2>&1)
    assert_contains "cd nonexistent fails" "$output" "No worktree"
  )
}

test_ls() {
  echo "── w ls ──"
  local repo
  repo=$(setup_repo "ls-test")

  (
    cd "$repo"
    w add ls-branch >/dev/null 2>&1
    cd "$repo"

    local raw
    raw=$(git -C "$repo" worktree list 2>&1)
    assert_contains "git worktree list shows ls-branch" "$raw" "ls-branch"
    assert_contains "ls marks current worktree" "$(w ls 2>&1)" "▶"
  )
}

test_ls_outside_worktree() {
  echo "── w ls (from outside repo) ──"
  local repo
  repo=$(setup_repo "ls-outside")

  (
    cd "$repo"
    w add ls-outside-branch >/dev/null 2>&1
  )

  # Run from a directory that is NOT a worktree — this triggered the
  # "path: inconsistent type for assignment" error when `local path=`
  # was declared inside the while loop in _w_ls_format.
  (
    cd "$TEST_ROOT"
    local output
    output=$(w ls 2>&1)
    local rc=$?
    assert_exit_code "w ls outside repo exits 0" "0" "$rc"
    if [[ "$output" != *"inconsistent type"* ]]; then
      pass "no zsh type error from _w_ls_format outside repo"
    else
      fail "_w_ls_format produced 'inconsistent type' error outside repo"
    fi
  )

  # Pipe worktree list directly into _w_ls_format from outside a repo
  # to specifically exercise the path variable scoping fix.
  (
    cd "$TEST_ROOT"
    local output
    output=$(git -C "$repo" worktree list | _w_ls_format 2>&1)
    local rc=$?
    assert_exit_code "_w_ls_format pipe exits 0 outside repo" "0" "$rc"
    if [[ "$output" != *"inconsistent type"* ]]; then
      pass "_w_ls_format no type error when piped outside repo"
    else
      fail "_w_ls_format type error when piped outside repo"
    fi
    assert_contains "_w_ls_format shows branch" "$output" "ls-outside-branch"
  )
}

test_rm() {
  echo "── w rm ──"
  local repo
  repo=$(setup_repo "rm-test")

  (
    cd "$repo"
    w add rm-target >/dev/null 2>&1
    assert_dir_exists "worktree exists before rm" "$TEST_ROOT/rm-test-worktrees/rm-target"

    # Simulate confirmation by piping the branch name
    cd "$repo"
    echo "rm-target" | w rm rm-target 2>&1 >/dev/null
    assert_dir_not_exists "worktree removed" "$TEST_ROOT/rm-test-worktrees/rm-target"
  )
}

test_rm_wrong_confirm() {
  echo "── w rm (wrong confirmation) ──"
  local repo
  repo=$(setup_repo "rm-abort")

  (
    cd "$repo"
    w add abort-branch >/dev/null 2>&1
    cd "$repo"
    local output
    output=$(echo "wrong-name" | w rm abort-branch 2>&1)
    assert_contains "aborts on wrong name" "$output" "Aborted"
    assert_dir_exists "worktree still exists" "$TEST_ROOT/rm-abort-worktrees/abort-branch"
  )
}

test_help() {
  echo "── w help ──"
  local output
  output=$(w help 2>&1)
  assert_contains "help shows usage" "$output" "git worktree helper"
  assert_contains "help shows name" "$output" "worktree — git worktree helper (aliases: w, wt)"
  assert_contains "help shows config" "$output" ".worktree.toml"
  assert_contains "help shows aliases" "$output" "are set up by default."
}

test_subcommand_help() {
  echo "── subcommand --help ──"
  local repo
  repo=$(setup_repo "help-test")

  (
    cd "$repo"
    local output

    output=$(w add --help 2>&1)
    assert_contains "add --help" "$output" "Create a new worktree"

    output=$(w rm --help 2>&1)
    assert_contains "rm --help" "$output" "Remove a worktree"

    output=$(w cd --help 2>&1)
    assert_contains "cd --help" "$output" "Change directory"

    output=$(w ls --help 2>&1)
    assert_contains "ls --help" "$output" "List worktrees"

    output=$(w dev --help 2>&1)
    assert_contains "dev --help" "$output" "Launch a tmux dev session"
  )
}

test_load_config_profile_matching() {
  echo "── _w_load_config (profile matching) ──"
  local repo
  repo=$(setup_repo "config-match")

  cat > "$repo/.worktree.toml" <<'TOML'
base_branch = "main"

[profile.frontend]
branches = "fe/*, frontend/*, ui/*"
session = "my-fe-session"

[[profile.frontend.setup]]
run = "echo setup-fe"

[[profile.frontend.pre]]
run = "echo pre-fe"

[[profile.frontend.windows]]
name = "proxy"
dir = "src/tsx"
run = "npm run proxy"

[[profile.frontend.windows]]
name = "fe"
run = "make run-fe"

[profile.backend]
branches = "be/*, backend/*, api/*"

[[profile.backend.setup]]
run = "echo setup-be"

[[profile.backend.windows]]
name = "server"
run = "make run"

[profile.default]
branches = "*"

[[profile.default.setup]]
run = "echo setup-default"

[[profile.default.windows]]
name = "shell"
run = "echo default-shell"
TOML

  # Short-form frontend match
  _w_load_config "$repo/.worktree.toml" "fe/my-feature"
  assert_eq "fe/* matches frontend" "frontend" "${W_PROFILE[name]}"
  assert_eq "frontend session override" "my-fe-session" "${W_PROFILE[session]}"
  assert_eq "frontend setup cmd" "echo setup-fe" "${W_SETUP_CMDS[1]}"
  assert_eq "frontend pre cmd" "echo pre-fe" "${W_PRE_CMDS[1]}"
  assert_eq "frontend window count" "2" "${#W_WINDOW_NAMES[@]}"
  assert_eq "frontend window 1 name" "proxy" "${W_WINDOW_NAMES[1]}"
  assert_eq "frontend window 1 dir" "src/tsx" "${W_WINDOW_DIRS[1]}"
  assert_eq "frontend window 1 cmd" "npm run proxy" "${W_WINDOW_CMDS[1]}"
  assert_eq "frontend window 2 name" "fe" "${W_WINDOW_NAMES[2]}"
  assert_eq "frontend window 2 cmd" "make run-fe" "${W_WINDOW_CMDS[2]}"

  # Long-form frontend match
  _w_load_config "$repo/.worktree.toml" "frontend/redesign"
  assert_eq "frontend/* matches frontend" "frontend" "${W_PROFILE[name]}"

  # ui/* frontend match
  _w_load_config "$repo/.worktree.toml" "ui/button-fix"
  assert_eq "ui/* matches frontend" "frontend" "${W_PROFILE[name]}"

  # Short-form backend match
  _w_load_config "$repo/.worktree.toml" "be/api-change"
  assert_eq "be/* matches backend" "backend" "${W_PROFILE[name]}"
  assert_eq "backend setup cmd" "echo setup-be" "${W_SETUP_CMDS[1]}"
  assert_eq "backend window count" "1" "${#W_WINDOW_NAMES[@]}"
  assert_eq "backend window 1 name" "server" "${W_WINDOW_NAMES[1]}"

  # Long-form backend match
  _w_load_config "$repo/.worktree.toml" "backend/auth-refactor"
  assert_eq "backend/* matches backend" "backend" "${W_PROFILE[name]}"

  # api/* backend match
  _w_load_config "$repo/.worktree.toml" "api/v2-endpoints"
  assert_eq "api/* matches backend" "backend" "${W_PROFILE[name]}"

  # Default fallback
  _w_load_config "$repo/.worktree.toml" "random-branch"
  assert_eq "unmatched falls to default" "default" "${W_PROFILE[name]}"
  assert_eq "default setup cmd" "echo setup-default" "${W_SETUP_CMDS[1]}"
}

test_load_config_first_match_wins() {
  echo "── _w_load_config (first match wins) ──"
  local repo
  repo=$(setup_repo "config-first")

  cat > "$repo/.worktree.toml" <<'TOML'
[profile.specific]
branches = "fe/auth*, frontend/auth*"

[[profile.specific.setup]]
run = "echo specific"

[profile.broad]
branches = "fe/*, frontend/*"

[[profile.broad.setup]]
run = "echo broad"
TOML

  _w_load_config "$repo/.worktree.toml" "fe/auth-fix"
  assert_eq "specific fe/ pattern wins over broad" "specific" "${W_PROFILE[name]}"

  _w_load_config "$repo/.worktree.toml" "frontend/auth-refactor"
  assert_eq "specific frontend/ pattern wins over broad" "specific" "${W_PROFILE[name]}"

  _w_load_config "$repo/.worktree.toml" "fe/other-thing"
  assert_eq "non-auth fe/ falls to broad" "broad" "${W_PROFILE[name]}"

  _w_load_config "$repo/.worktree.toml" "frontend/other-thing"
  assert_eq "non-auth frontend/ falls to broad" "broad" "${W_PROFILE[name]}"
}

test_load_config_no_match_no_default() {
  echo "── _w_load_config (no match, no default) ──"
  local repo
  repo=$(setup_repo "config-nomatch")

  cat > "$repo/.worktree.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"

[[profile.frontend.setup]]
run = "echo fe"
TOML

  _w_load_config "$repo/.worktree.toml" "random-branch"
  local rc=$?
  assert_eq "returns 1 when no match and no default" "1" "$rc"
}

test_load_config_missing_file() {
  echo "── _w_load_config (missing file) ──"
  _w_load_config "/nonexistent/.worktree.toml" "anything"
  local rc=$?
  assert_eq "returns 1 for missing file" "1" "$rc"
}

test_load_config_comments_and_whitespace() {
  echo "── _w_load_config (comments & whitespace) ──"
  local repo
  repo=$(setup_repo "config-comments")

  cat > "$repo/.worktree.toml" <<'TOML'
# This is a comment
base_branch = "develop"   # inline comment

  [profile.default]   # another comment
  branches = "*"

  [[profile.default.setup]]
  run = "echo hello"   # trailing comment
TOML

  _w_load_config "$repo/.worktree.toml" "anything"
  assert_eq "comments stripped, profile matches" "default" "${W_PROFILE[name]}"
  assert_eq "comments stripped from value" "echo hello" "${W_SETUP_CMDS[1]}"
}

test_setup_runs_commands() {
  echo "── _w_run_setup ──"
  local repo
  repo=$(setup_repo "setup-run")

  cat > "$repo/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.setup]]
run = "touch .setup-marker-1"

[[profile.default.setup]]
run = "touch .setup-marker-2"

[[profile.default.windows]]
name = "shell"
run = "echo hi"
TOML

  (
    cd "$repo"
    w add setup-test >/dev/null 2>&1
  )

  local wt="$TEST_ROOT/setup-run-worktrees/setup-test"
  if [[ -f "$wt/.setup-marker-1" && -f "$wt/.setup-marker-2" ]]; then
    pass "setup commands created marker files"
  else
    fail "setup commands did not create marker files"
  fi
}

test_add_from_worktree_uses_base() {
  echo "── w add from worktree uses base branch ──"
  local repo
  repo=$(setup_repo "add-from-wt")

  (
    cd "$repo"
    # Create a worktree with a diverged commit
    w add diverged-branch >/dev/null 2>&1
    echo "diverged" >> README.md
    git add README.md
    git commit -m "diverged commit" >/dev/null 2>&1

    # Now from inside this diverged worktree, create another branch
    # It should be based on main, not on diverged-branch
    w add fresh-from-wt >/dev/null 2>&1
  )

  local main_commit diverged_commit fresh_commit
  main_commit=$(git -C "$repo" rev-parse main)
  diverged_commit=$(git -C "$TEST_ROOT/add-from-wt-worktrees/diverged-branch" rev-parse HEAD)
  fresh_commit=$(git -C "$TEST_ROOT/add-from-wt-worktrees/fresh-from-wt" rev-parse HEAD)

  assert_eq "fresh branch based on main, not diverged" "$main_commit" "$fresh_commit"
  if [[ "$fresh_commit" != "$diverged_commit" ]]; then
    pass "fresh branch is NOT based on diverged worktree"
  else
    fail "fresh branch incorrectly based on diverged worktree"
  fi
}

test_not_in_repo() {
  echo "── w outside git repo ──"
  (
    cd "$TEST_ROOT"
    # With a non-fallback subcommand, should still error
    local output
    output=$(w add test 2>&1)
    local rc=$?
    assert_contains "error outside repo with subcommand" "$output" "Not in a git repository"
    assert_exit_code "nonzero exit outside repo with subcommand" "1" "$rc"

    # Bare w should not error about "not in a git repository"
    # Hide fzf so _w_fzf_all returns quickly with "fzf not installed"
    output=$(PATH="$NOTOOLS_BIN" w 2>&1)
    if [[ "$output" != *"Not in a git repository"* ]]; then
      pass "bare w outside repo falls back to --all"
    else
      fail "bare w outside repo should not complain about git"
    fi

    # w ls outside repo should print, not require fzf
    output=$(PATH="$NOTOOLS_BIN" w ls 2>&1)
    if [[ "$output" != *"Not in a git repository"* && "$output" != *"fzf not installed"* ]]; then
      pass "w ls outside repo prints worktrees without fzf"
    else
      fail "w ls outside repo should not require fzf or complain about git"
    fi
  )
}

test_dev_no_config() {
  echo "── w dev (no .worktree.toml) ──"
  local repo
  repo=$(setup_repo "dev-noconfig")

  (
    cd "$repo"
    w add dev-test >/dev/null 2>&1
    cd "$TEST_ROOT/dev-noconfig-worktrees/dev-test"
    local output
    output=$(w dev 2>&1)
    assert_contains "dev fails without config" "$output" "No .worktree.toml"
  )
}

test_dev_no_tmux() {
  echo "── w dev (tmux not available) ──"
  local repo
  repo=$(setup_repo "dev-notmux")

  cat > "$repo/.worktree.toml" <<'TOML'
[profile.default]
branches = "*"

[[profile.default.windows]]
name = "shell"
run = "echo hi"
TOML

  (
    cd "$repo"
    w add tmux-test >/dev/null 2>&1
    cd "$TEST_ROOT/dev-notmux-worktrees/tmux-test"

    # Temporarily hide tmux from PATH
    local output
    output=$(PATH="$NOTOOLS_BIN" w dev 2>&1)
    if [[ "$output" == *"tmux not installed"* || "$output" == *"Starting dev session"* ]]; then
      # Either tmux isn't available (expected) or it is (also fine)
      pass "dev handles tmux availability correctly"
    else
      fail "dev unexpected output: $output"
    fi
  )
}

test_shortcut_syntax() {
  echo "── w <branch> shortcut ──"
  local repo
  repo=$(setup_repo "shortcut")

  (
    cd "$repo"
    # First call creates the worktree
    w shortcut-branch >/dev/null 2>&1
    assert_dir_exists "shortcut creates worktree" "$TEST_ROOT/shortcut-worktrees/shortcut-branch"

    # Go back to main repo, then use shortcut again — should cd, not re-add
    cd "$repo"
    local output
    output=$(w shortcut-branch 2>&1)
    # Should NOT say "Creating worktree" — it already exists
    if [[ "$output" != *"Creating worktree"* ]]; then
      pass "shortcut cd's into existing worktree without re-creating"
    else
      fail "shortcut tried to re-create existing worktree"
    fi
  )
}

test_slash_branches() {
  echo "── w add with slashes in branch name ──"
  local repo
  repo=$(setup_repo "slash-test")

  (
    cd "$repo"
    w add fe/deep/nested >/dev/null 2>&1
    assert_dir_exists "nested slash branch" "$TEST_ROOT/slash-test-worktrees/fe/deep/nested"
  )
}

test_repo_name_from_url() {
  echo "── _w_repo_name_from_url ──"
  local result

  result=$(_w_repo_name_from_url "git@github.com:org/my-project.git")
  assert_eq "ssh url with .git" "my-project" "$result"

  result=$(_w_repo_name_from_url "https://github.com/org/my-project.git")
  assert_eq "https url with .git" "my-project" "$result"

  result=$(_w_repo_name_from_url "git@github.com:org/my-project")
  assert_eq "ssh url without .git" "my-project" "$result"

  result=$(_w_repo_name_from_url "https://github.com/org/my-project")
  assert_eq "https url without .git" "my-project" "$result"
}

test_clone_bare() {
  echo "── w clone (bare) ──"
  # Create a bare remote to clone from
  local bare_remote="$TEST_ROOT/clone-bare-remote.git"
  git init --bare "$bare_remote" >/dev/null 2>&1
  local tmp_clone="$TEST_ROOT/clone-bare-tmp"
  git clone "$bare_remote" "$tmp_clone" >/dev/null 2>&1
  (
    cd "$tmp_clone"
    git checkout -b main >/dev/null 2>&1
    echo "init" > README.md
    git add README.md
    git commit -m "initial" >/dev/null 2>&1
    git push -u origin main >/dev/null 2>&1
  )

  local clone_dir="$TEST_ROOT/clone-bare-workspace"
  mkdir -p "$clone_dir"
  (
    cd "$clone_dir"
    local output
    output=$(w clone "$bare_remote" 2>&1)
    assert_contains "clone shows package emoji" "$output" "📦"
    assert_contains "clone shows ready" "$output" "Ready"
    assert_dir_exists "bare repo created" "$clone_dir/clone-bare-remote"
  )
}

test_clone_with_branch() {
  echo "── w clone (with branch) ──"
  # Create a bare remote to clone from
  local bare_remote="$TEST_ROOT/clone-branch-remote.git"
  git init --bare "$bare_remote" >/dev/null 2>&1
  local tmp_clone="$TEST_ROOT/clone-branch-tmp"
  git clone "$bare_remote" "$tmp_clone" >/dev/null 2>&1
  (
    cd "$tmp_clone"
    git checkout -b main >/dev/null 2>&1
    echo "init" > README.md
    git add README.md
    git commit -m "initial" >/dev/null 2>&1
    git push -u origin main >/dev/null 2>&1
  )

  # Now clone it with w clone and a branch
  local clone_dir="$TEST_ROOT/clone-with-branch"
  mkdir -p "$clone_dir"
  (
    cd "$clone_dir"
    local output
    output=$(w clone "$bare_remote" fe/test-feature 2>&1)
    assert_contains "clone shows worktree emoji" "$output" "🌿"
    assert_dir_exists "worktree created from clone" "$clone_dir/clone-branch-remote-worktrees/fe/test-feature"
  )
}

test_clone_no_url() {
  echo "── w clone (no url) ──"
  local output
  output=$(w clone 2>&1)
  assert_contains "clone no url shows usage" "$output" "usage:"
}

test_clone_already_exists() {
  echo "── w clone (already exists) ──"
  local bare_remote="$TEST_ROOT/clone-dup-remote.git"
  git init --bare "$bare_remote" >/dev/null 2>&1
  local tmp_clone="$TEST_ROOT/clone-dup-tmp"
  git clone "$bare_remote" "$tmp_clone" >/dev/null 2>&1
  (
    cd "$tmp_clone"
    git checkout -b main >/dev/null 2>&1
    echo "init" > README.md
    git add README.md
    git commit -m "initial" >/dev/null 2>&1
    git push -u origin main >/dev/null 2>&1
  )

  local clone_dir="$TEST_ROOT/clone-dup-workspace"
  mkdir -p "$clone_dir"
  (
    cd "$clone_dir"
    w clone "$bare_remote" >/dev/null 2>&1
    local output
    output=$(w clone "$bare_remote" 2>&1)
    assert_contains "clone already exists" "$output" "already exists"
  )
}

test_clone_help() {
  echo "── w clone --help ──"
  local output
  output=$(w clone --help 2>&1)
  assert_contains "clone help" "$output" "Clone a repository"
}

test_resolve_branch_url() {
  echo "── _w_resolve_branch_url ──"

  # Valid tree URLs
  local result
  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/main" 2>/dev/null)
  assert_eq "simple branch" "main" "$result"

  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/feat/my-feature" 2>/dev/null)
  assert_eq "slash branch" "feat/my-feature" "$result"

  result=$(_w_resolve_branch_url "https://github.com/tmack/worktrees/tree/claude/pink-dolphins-7864b7" 2>/dev/null)
  assert_eq "deeply nested branch" "claude/pink-dolphins-7864b7" "$result"

  result=$(_w_resolve_branch_url "https://github.com/org/repo/tree/feat/foo/" 2>/dev/null)
  assert_eq "strips trailing slash" "feat/foo" "$result"

  result=$(_w_resolve_branch_url "http://github.com/org/repo/tree/my-branch" 2>/dev/null)
  assert_eq "http tree url" "my-branch" "$result"

  # Invalid inputs
  _w_resolve_branch_url "feat/login" >/dev/null 2>&1
  assert_exit_code "plain branch returns 1" "1" "$?"

  _w_resolve_branch_url "https://github.com/org/repo/pull/42" >/dev/null 2>&1
  assert_exit_code "pr url returns 1" "1" "$?"

  _w_resolve_branch_url "https://gitlab.com/org/repo/tree/main" >/dev/null 2>&1
  assert_exit_code "non-github tree url returns 1" "1" "$?"

  _w_resolve_branch_url "https://github.com/org/repo/tree/" >/dev/null 2>&1
  assert_exit_code "tree url without branch returns 1" "1" "$?"
}

test_add_branch_tree_url() {
  echo "── w add <tree-url> ──"
  local repo
  repo=$(setup_repo "tree-url")

  (
    cd "$repo"
    git checkout -b tree-url-branch >/dev/null 2>&1
    echo "x" > tree-url.txt
    git add tree-url.txt
    git commit -m "tree url branch" >/dev/null 2>&1
    git push origin tree-url-branch >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D tree-url-branch >/dev/null 2>&1
  )

  local output
  output=$(cd "$repo" && w add "https://github.com/org/repo/tree/tree-url-branch" 2>&1)
  assert_contains "shows resolved message" "$output" "Resolved branch URL"
  assert_dir_exists "worktree created" "$TEST_ROOT/tree-url-worktrees/tree-url-branch"
}

test_add_slash_branch_tree_url() {
  echo "── w add <tree-url> (slash branch) ──"
  local repo
  repo=$(setup_repo "tree-url-slash")

  (
    cd "$repo"
    git checkout -b feat/tree-nested >/dev/null 2>&1
    echo "x" > nested.txt
    git add nested.txt
    git commit -m "nested" >/dev/null 2>&1
    git push origin feat/tree-nested >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D feat/tree-nested >/dev/null 2>&1
  )

  cd "$repo" && w add "https://github.com/org/repo/tree/feat/tree-nested" >/dev/null 2>&1
  assert_dir_exists "slash branch worktree created" "$TEST_ROOT/tree-url-slash-worktrees/feat/tree-nested"
}

test_shortcut_tree_url() {
  echo "── w <tree-url> shortcut ──"
  local repo
  repo=$(setup_repo "tree-shortcut")

  (
    cd "$repo"
    git checkout -b tree-shortcut >/dev/null 2>&1
    git push origin tree-shortcut >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D tree-shortcut >/dev/null 2>&1
  )

  local output
  output=$(cd "$repo" && w "https://github.com/org/repo/tree/tree-shortcut" 2>&1)
  assert_contains "shortcut resolves tree url" "$output" "Resolved branch URL"
  assert_dir_exists "shortcut creates worktree" "$TEST_ROOT/tree-shortcut-worktrees/tree-shortcut"
}

# ── _w_resolve_pr_url ─────────────────────────────────────────────

test_resolve_pr_url() {
  echo "── _w_resolve_pr_url ──"

  # Non-PR strings should return 1
  _w_resolve_pr_url "feat/login" >/dev/null 2>&1
  assert_exit_code "plain branch name returns 1" "1" "$?"

  _w_resolve_pr_url "" >/dev/null 2>&1
  assert_exit_code "empty string returns 1" "1" "$?"

  _w_resolve_pr_url "https://gitlab.com/org/repo/merge_requests/42" >/dev/null 2>&1
  assert_exit_code "non-github url returns 1" "1" "$?"

  _w_resolve_pr_url "https://github.com/org/repo/pull/" >/dev/null 2>&1
  assert_exit_code "url missing pr number returns 1" "1" "$?"

  _w_resolve_pr_url "https://github.com/org/repo/issues/42" >/dev/null 2>&1
  assert_exit_code "issues url returns 1" "1" "$?"

  # Valid PR URL patterns — without gh available all should fail with the gh error,
  # not with "not a PR URL" (i.e. pattern matching must succeed).
  local output
  output=$(PATH="$NOTOOLS_BIN" _w_resolve_pr_url "https://github.com/org/repo/pull/42" 2>&1)
  assert_contains "https pull url reaches gh check" "$output" "gh CLI not installed"

  output=$(PATH="$NOTOOLS_BIN" _w_resolve_pr_url "https://github.com/org/repo/pulls/42" 2>&1)
  assert_contains "https pulls url reaches gh check" "$output" "gh CLI not installed"

  output=$(PATH="$NOTOOLS_BIN" _w_resolve_pr_url "https://github.com/org/repo/pull/42/" 2>&1)
  assert_contains "trailing slash url reaches gh check" "$output" "gh CLI not installed"

  output=$(PATH="$NOTOOLS_BIN" _w_resolve_pr_url "http://github.com/org/repo/pull/1" 2>&1)
  assert_contains "http pull url reaches gh check" "$output" "gh CLI not installed"

  # /pulls/ must be normalised to /pull/ before gh is called —
  # the gh error message (or "Failed to resolve") must not contain /pulls/
  output=$(PATH="$NOTOOLS_BIN" _w_resolve_pr_url "https://github.com/org/repo/pulls/42" 2>&1)
  if [[ "$output" != *"/pulls/"* ]]; then
    pass "/pulls/ normalised to /pull/ before gh call"
  else
    fail "/pulls/ was NOT normalised — still present in output"
  fi
}

# ── w add: remote branch tracking ────────────────────────────────

test_add_remote_branch_tracking() {
  echo "── w add (remote branch tracking) ──"
  local repo
  repo=$(setup_repo "remote-track")

  # Push a branch to the remote then delete the local copy so it only
  # exists on origin — simulates a freshly pushed branch.
  (
    cd "$repo"
    git checkout -b remote-only >/dev/null 2>&1
    echo "remote" > remote-file.txt
    git add remote-file.txt
    git commit -m "remote branch commit" >/dev/null 2>&1
    git push origin remote-only >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D remote-only >/dev/null 2>&1

    w add remote-only >/dev/null 2>&1
  )

  local wt_dir="$TEST_ROOT/remote-track-worktrees/remote-only"
  assert_dir_exists "worktree created for remote-only branch" "$wt_dir"

  local branch
  branch=$(git -C "$wt_dir" rev-parse --abbrev-ref HEAD 2>/dev/null)
  assert_eq "worktree is on remote-only branch" "remote-only" "$branch"
}

test_add_remote_branch_upstream() {
  echo "── w add (remote branch upstream tracking) ──"
  local repo
  repo=$(setup_repo "remote-upstream")

  (
    cd "$repo"
    git checkout -b tracked-remote >/dev/null 2>&1
    echo "x" > tracked.txt
    git add tracked.txt
    git commit -m "tracked" >/dev/null 2>&1
    git push origin tracked-remote >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D tracked-remote >/dev/null 2>&1

    w add tracked-remote >/dev/null 2>&1
  )

  local wt_dir="$TEST_ROOT/remote-upstream-worktrees/tracked-remote"
  local upstream
  upstream=$(git -C "$wt_dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)
  assert_eq "remote branch has upstream tracking" "origin/tracked-remote" "$upstream"
}

test_add_remote_branch_message() {
  echo "── w add (remote branch output message) ──"
  local repo
  repo=$(setup_repo "remote-msg")

  (
    cd "$repo"
    git checkout -b msg-remote >/dev/null 2>&1
    echo "x" > msg.txt
    git add msg.txt
    git commit -m "msg" >/dev/null 2>&1
    git push origin msg-remote >/dev/null 2>&1
    git checkout main >/dev/null 2>&1
    git branch -D msg-remote >/dev/null 2>&1
  )

  local output
  output=$(cd "$repo" && w add msg-remote 2>&1)
  assert_contains "output mentions tracking origin" "$output" "tracking origin/msg-remote"
}

# ── w add PR URL (no gh CLI) ──────────────────────────────────────

test_add_pr_url_no_gh() {
  echo "── w add <pr-url> (no gh CLI) ──"
  local repo
  repo=$(setup_repo "pr-url-no-gh")

  (
    cd "$repo"
    local output
    output=$(PATH="$NOTOOLS_BIN" w add "https://github.com/org/repo/pull/1" 2>&1)
    assert_contains "w add pr-url without gh errors" "$output" "gh CLI not installed"
  )
}

test_shortcut_pr_url_no_gh() {
  echo "── w <pr-url> shortcut (no gh CLI) ──"
  local repo
  repo=$(setup_repo "pr-shortcut-no-gh")

  (
    cd "$repo"
    local output
    output=$(PATH="$NOTOOLS_BIN" w "https://github.com/org/repo/pull/1" 2>&1)
    assert_contains "w pr-url shortcut without gh errors" "$output" "gh CLI not installed"
  )
}

# ── w add --help updated content ─────────────────────────────────

test_add_help_pr_url() {
  echo "── w add --help (PR URL / branch URL content) ──"
  local output
  output=$(w add --help 2>&1)
  assert_contains "add help mentions github-pr-url" "$output" "github-pr-url"
  assert_contains "add help mentions github-branch-url" "$output" "github-branch-url"
  assert_contains "add help shows Examples section" "$output" "Examples:"
}

# ── w help: pr-url entry ─────────────────────────────────────────

test_help_pr_url_entry() {
  echo "── w help (pr-url line) ──"
  local output
  output=$(w help 2>&1)
  assert_contains "help shows pr-url entry" "$output" "pr-url"
}

# ── dependency bootstrap ──────────────────────────────────────────

test_bootstrap_deps() {
  echo "── _w_bootstrap_deps ──"
  local repo
  repo=$(setup_repo "deps")

  # node_modules at root is cloned into the new worktree
  (
    cd "$repo"
    mkdir -p "$repo/node_modules/pkg"
    echo "module.exports = 1" > "$repo/node_modules/pkg/index.js"
    w add deps-basic >/dev/null 2>&1
    assert_dir_exists "node_modules cloned" "$TEST_ROOT/deps-worktrees/deps-basic/node_modules"
    if [[ -f "$TEST_ROOT/deps-worktrees/deps-basic/node_modules/pkg/index.js" ]]; then
      pass "node_modules contents cloned"
    else
      fail "node_modules contents not cloned"
    fi
  )

  # nested dep dir is cloned at its relative path
  local repo2
  repo2=$(setup_repo "deps-nested")
  (
    cd "$repo2"
    mkdir -p "$repo2/frontend/node_modules/pkg"
    echo "x" > "$repo2/frontend/node_modules/pkg/index.js"
    w add nested >/dev/null 2>&1
    assert_dir_exists "nested node_modules cloned" \
      "$TEST_ROOT/deps-nested-worktrees/nested/frontend/node_modules"
  )

  # WORKTREE_NO_DEP_BOOTSTRAP disables the clone
  local repo3
  repo3=$(setup_repo "deps-off")
  (
    cd "$repo3"
    mkdir -p "$repo3/node_modules/pkg"
    echo "x" > "$repo3/node_modules/pkg/index.js"
    WORKTREE_NO_DEP_BOOTSTRAP=1 w add off >/dev/null 2>&1
    assert_dir_not_exists "bootstrap disabled by env" \
      "$TEST_ROOT/deps-off-worktrees/off/node_modules"
  )

  # WORKTREE_DEP_DIRS overrides which dirs are copied
  local repo4
  repo4=$(setup_repo "deps-override")
  (
    cd "$repo4"
    mkdir -p "$repo4/.venv/bin" "$repo4/node_modules"
    echo "x" > "$repo4/.venv/bin/activate"
    echo "x" > "$repo4/node_modules/marker"
    WORKTREE_DEP_DIRS=".venv" w add override >/dev/null 2>&1
    assert_dir_exists "override dir cloned" "$TEST_ROOT/deps-override-worktrees/override/.venv"
    assert_dir_not_exists "non-override dir skipped" \
      "$TEST_ROOT/deps-override-worktrees/override/node_modules"
  )

  # does not clobber a dep dir already present in the worktree
  local repo5
  repo5=$(setup_repo "deps-existing")
  mkdir -p "$repo5/vendor"; echo "fresh" > "$repo5/vendor/lib"
  local dest="$TEST_ROOT/preexist-dest"
  mkdir -p "$dest/vendor"; echo "PREEXISTING" > "$dest/vendor/lib"
  _w_bootstrap_deps "$repo5" "$dest"
  assert_eq "existing dep dir not clobbered" "PREEXISTING" "$(cat "$dest/vendor/lib")"

  # bare repo is a no-op (nothing to copy from)
  local bare_dest="$TEST_ROOT/from-bare-dest"
  mkdir -p "$bare_dest"
  _w_bootstrap_deps "$TEST_ROOT/deps-bare.git" "$bare_dest"
  if [[ -z "$(ls -A "$bare_dest")" ]]; then
    pass "bare repo bootstrap is a no-op"
  else
    fail "bare repo bootstrap copied something"
  fi
}

test_dep_dirs_toml() {
  echo "── _w_resolve_dep_dirs (.worktree.toml) ──"
  local repo
  repo=$(setup_repo "dep-toml")
  cat > "$repo/.worktree.toml" <<'TOML'
dep_dirs = "shared_vendor"

[profile.frontend]
branches = "fe/*, ui/*"
dep_dirs = "frontend/node_modules"

[profile.default]
branches = "*"
TOML

  local res
  res=$(_w_resolve_dep_dirs "$repo" "fe/x" | tr '\n' ' '); res="${res% }"
  assert_eq "top-level replaces defaults, profile extends it" \
    "shared_vendor frontend/node_modules" "$res"

  res=$(_w_resolve_dep_dirs "$repo" "random-branch" | tr '\n' ' '); res="${res% }"
  assert_eq "unmatched branch: top-level base only" \
    "shared_vendor" "$res"

  res=$(WORKTREE_DEP_DIRS="only_this" _w_resolve_dep_dirs "$repo" "fe/x" | tr '\n' ' '); res="${res% }"
  assert_eq "env var replaces the whole set" "only_this" "$res"

  # no top-level dep_dirs: profile extends the built-in defaults
  local repo_nb
  repo_nb=$(setup_repo "dep-nobase")
  cat > "$repo_nb/.worktree.toml" <<'TOML'
[profile.frontend]
branches = "fe/*"
dep_dirs = "frontend/node_modules"
TOML
  res=$(_w_resolve_dep_dirs "$repo_nb" "fe/x" | tr '\n' ' '); res="${res% }"
  assert_eq "no top-level: profile extends built-ins" \
    "node_modules vendor frontend/node_modules" "$res"

  # end-to-end: top-level replaces built-ins, profile extends the clone
  local repo2
  repo2=$(setup_repo "dep-toml-e2e")
  cat > "$repo2/.worktree.toml" <<'TOML'
dep_dirs = "shared_vendor"

[profile.default]
branches = "*"
dep_dirs = "extra_pkgs"
TOML
  (
    cd "$repo2"
    mkdir -p "$repo2/node_modules" "$repo2/shared_vendor" "$repo2/extra_pkgs"
    echo x > "$repo2/node_modules/m"
    echo x > "$repo2/shared_vendor/m"
    echo x > "$repo2/extra_pkgs/m"
    w add e2e >/dev/null 2>&1
    assert_dir_not_exists "builtin node_modules replaced by top-level" \
      "$TEST_ROOT/dep-toml-e2e-worktrees/e2e/node_modules"
    assert_dir_exists "top-level base dir cloned" \
      "$TEST_ROOT/dep-toml-e2e-worktrees/e2e/shared_vendor"
    assert_dir_exists "profile dep dir cloned" \
      "$TEST_ROOT/dep-toml-e2e-worktrees/e2e/extra_pkgs"
  )
}

# Free `main` in the clone, give it a worktree, and (unless "unmoved") move
# the remote ahead from a second clone. Echoes the repo dir. Independent of
# init.defaultBranch; prints nothing extra, and echoes "FIXTURE-BROKEN" paths
# via a non-moving remote so tests fail loudly.
_sync_fixture() {
  local name="$1" mode="${2:-moved}"
  local repo wts pusher bare before after
  repo=$(setup_repo "$name")
  wts="$TEST_ROOT/${name}-worktrees"
  pusher="$TEST_ROOT/${name}-pusher"
  bare="$TEST_ROOT/${name}-bare.git"
  if [[ "$mode" != "maincheckout" ]]; then
    git -C "$repo" checkout --detach -q >/dev/null 2>&1
    mkdir -p "$wts"
    git -C "$repo" worktree add "$wts/main" main -q >/dev/null 2>&1
  fi
  if [[ "$mode" == "moved" || "$mode" == "maincheckout" ]]; then
    before=$(git -C "$bare" rev-parse refs/heads/main)
    git clone -b main "$bare" "$pusher" -q >/dev/null 2>&1
    echo moved > "$pusher/moved.txt"
    git -C "$pusher" add moved.txt
    git -C "$pusher" commit -qm "remote moved" >/dev/null 2>&1
    git -C "$pusher" push -q origin main >/dev/null 2>&1
    after=$(git -C "$bare" rev-parse refs/heads/main)
    if [[ "$before" == "$after" || "$after" != "$(git -C "$pusher" rev-parse HEAD)" ]]; then
      echo "FIXTURE-BROKEN: remote main did not move" >&2
      echo "$TEST_ROOT/fixture-broken"
      return 0
    fi
  fi
  echo "$repo"
}

test_cd_failure() {
  echo "── cd failure is not ignored ──"
  local repo wts rc
  repo=$(setup_repo "cd-fail"); wts="$TEST_ROOT/cd-fail-worktrees"
  mkdir -p "$wts/target"
  (
    cd "$repo" && w add rm-guard >/dev/null 2>&1
    cd "$wts/rm-guard"
    cd() { return 1; }
    echo rm-guard | _w_rm "$repo" "$wts" rm-guard >/dev/null 2>&1
  )
  assert_dir_exists "_w_rm keeps the worktree when it cannot leave it" "$wts/rm-guard"
  ( cd() { return 1; }; _w_add "$repo" "$wts" target >/dev/null 2>&1 ); rc=$?
  [[ $rc -ne 0 ]] && pass "_w_add (existing) returns non-zero when cd fails" || fail "_w_add ignored a failed cd"
}

test_sync() {
  echo "── w sync ──"
  local repo wts rc out before

  repo=$(_sync_fixture "sync-ff"); wts="$TEST_ROOT/sync-ff-worktrees"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "clean main: exit 0" 0 "$rc"
  [[ -f "$wts/main/moved.txt" ]] && pass "clean main fast-forwarded" || fail "clean main not fast-forwarded"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "already current: exit 0" 0 "$rc"

  repo=$(_sync_fixture "sync-dirty"); wts="$TEST_ROOT/sync-dirty-worktrees"
  echo scribble >> "$wts/main/README.md"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "dirty main: exit 2" 2 "$rc"
  [[ ! -f "$wts/main/moved.txt" ]] && pass "dirty main not fast-forwarded" || fail "dirty main was fast-forwarded"
  grep -q scribble "$wts/main/README.md" && pass "dirty main: edit kept" || fail "dirty main: edit lost"
  assert_eq "dirty main: never stashed" "" "$(git -C "$wts/main" stash list)"

  repo=$(_sync_fixture "sync-untracked"); wts="$TEST_ROOT/sync-untracked-worktrees"
  echo scratch > "$wts/main/untracked.txt"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "untracked-only main: exit 2" 2 "$rc"
  [[ ! -f "$wts/main/moved.txt" ]] && pass "untracked-only main not fast-forwarded" || fail "untracked-only main was fast-forwarded"
  [[ -f "$wts/main/untracked.txt" ]] && pass "untracked file kept" || fail "untracked file removed"
  assert_eq "untracked-only main: never stashed" "" "$(git -C "$wts/main" stash list)"

  # Default branch checked out in the main repo itself (ordinary clone)
  repo=$(_sync_fixture "sync-maincheckout" maincheckout); wts="$TEST_ROOT/sync-maincheckout-worktrees"
  echo scribble >> "$repo/README.md"
  echo scratch > "$repo/untracked.txt"
  out=$(_w_sync "$repo" "$wts" 2>&1); rc=$?
  assert_exit_code "dirty main checkout: exit 0 (fetched only)" 0 "$rc"
  assert_contains "dirty main checkout: says not updated" "$out" "fetched only, not updated"
  assert_contains "dirty main checkout: prints manual command" "$out" "git -C \"$repo\" merge --ff-only origin/main"
  [[ ! -f "$repo/moved.txt" ]] && pass "dirty main checkout not fast-forwarded" || fail "dirty main checkout was fast-forwarded"
  grep -q scribble "$repo/README.md" && pass "dirty main checkout: edit kept" || fail "dirty main checkout: edit lost"
  [[ -f "$repo/untracked.txt" ]] && pass "dirty main checkout: untracked kept" || fail "dirty main checkout: untracked removed"
  assert_eq "dirty main checkout: never stashed" "" "$(git -C "$repo" stash list)"

  repo=$(_sync_fixture "sync-maincheckout-clean" maincheckout); wts="$TEST_ROOT/sync-maincheckout-clean-worktrees"
  before=$(git -C "$repo" rev-parse HEAD)
  out=$(_w_sync "$repo" "$wts" 2>&1); rc=$?
  assert_exit_code "clean main checkout: exit 0 (fetched only)" 0 "$rc"
  assert_contains "clean main checkout: says not updated" "$out" "fetched only, not updated"
  [[ ! -f "$repo/moved.txt" ]] && pass "clean main checkout not fast-forwarded" || fail "clean main checkout was fast-forwarded"
  assert_eq "clean main checkout: HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"

  repo=$(_sync_fixture "sync-spaces" unmoved); wts="$TEST_ROOT/sync spaces-worktrees"
  mkdir -p "$wts"
  git -C "$repo" checkout --detach -q >/dev/null 2>&1
  git -C "$repo" worktree remove --force "$TEST_ROOT/sync-spaces-worktrees/main" >/dev/null 2>&1
  git -C "$repo" worktree add "$wts/main" main -q >/dev/null 2>&1
  echo local > "$wts/main/local.txt"
  git -C "$wts/main" add local.txt
  git -C "$wts/main" commit -qm local >/dev/null 2>&1
  out=$(_w_sync "$repo" "$wts" 2>&1); rc=$?
  assert_exit_code "ahead hint with spaced path: exit 2" 2 "$rc"
  assert_contains "ahead hint quotes a path containing a space" "$out" "git -C \"$wts/main\" reset --keep origin/main"

  repo=$(_sync_fixture "sync-dirty-current" unmoved); wts="$TEST_ROOT/sync-dirty-current-worktrees"
  echo scribble >> "$wts/main/README.md"
  echo scratch > "$wts/main/untracked.txt"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "dirty + current: exit 0" 0 "$rc"
  [[ -f "$wts/main/untracked.txt" ]] && pass "dirty + current: untracked kept" || fail "dirty + current: untracked removed"
  grep -q scribble "$wts/main/README.md" && pass "dirty + current: edit kept" || fail "dirty + current: edit lost"
  assert_eq "dirty + current: no stash" "" "$(git -C "$wts/main" stash list)"

  repo=$(_sync_fixture "sync-ahead" unmoved); wts="$TEST_ROOT/sync-ahead-worktrees"
  echo local > "$wts/main/local.txt"
  git -C "$wts/main" add local.txt
  git -C "$wts/main" commit -qm "stray" >/dev/null 2>&1
  before=$(git -C "$wts/main" rev-parse HEAD)
  out=$(_w_sync "$repo" "$wts" 2>&1); rc=$?
  assert_exit_code "purely ahead main: exit 2" 2 "$rc"
  assert_contains "purely ahead main mentions origin/main" "$out" "origin/main"
  assert_eq "purely ahead main keeps its commits" "$before" "$(git -C "$wts/main" rev-parse HEAD)"

  repo=$(_sync_fixture "sync-diverged"); wts="$TEST_ROOT/sync-diverged-worktrees"
  echo local > "$wts/main/local.txt"
  git -C "$wts/main" add local.txt
  git -C "$wts/main" commit -qm "stray" >/dev/null 2>&1
  before=$(git -C "$wts/main" rev-parse HEAD)
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "diverged main: exit 2" 2 "$rc"
  assert_eq "diverged main untouched" "$before" "$(git -C "$wts/main" rev-parse HEAD)"
  [[ ! -f "$wts/main/moved.txt" ]] && pass "diverged main not merged" || fail "diverged main was merged"

  # Ignored file that the fast-forward would overwrite must survive.
  repo=$(_sync_fixture "sync-ignored" unmoved); wts="$TEST_ROOT/sync-ignored-worktrees"
  echo moved.txt > "$repo/.git/info/exclude"
  echo precious > "$wts/main/moved.txt"
  git clone -b main "$TEST_ROOT/sync-ignored-bare.git" "$TEST_ROOT/sync-ignored-pusher" -q >/dev/null 2>&1
  echo moved > "$TEST_ROOT/sync-ignored-pusher/moved.txt"
  git -C "$TEST_ROOT/sync-ignored-pusher" add moved.txt
  git -C "$TEST_ROOT/sync-ignored-pusher" commit -qm "remote moved" >/dev/null 2>&1
  git -C "$TEST_ROOT/sync-ignored-pusher" push -q origin main >/dev/null 2>&1
  assert_eq "ignored fixture: remote moved" \
    "$(git -C "$TEST_ROOT/sync-ignored-pusher" rev-parse HEAD)" \
    "$(git -C "$TEST_ROOT/sync-ignored-bare.git" rev-parse refs/heads/main)"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "ignored file in the way: exit 2" 2 "$rc"
  assert_eq "ignored file preserved" "precious" "$(cat "$wts/main/moved.txt")"

  repo=$(_sync_fixture "sync-branch"); wts="$TEST_ROOT/sync-branch-worktrees"
  git -C "$wts/main" checkout -b other -q >/dev/null 2>&1
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "main worktree on other branch: exit 2" 2 "$rc"
  [[ ! -f "$wts/main/moved.txt" ]] && pass "other-branch worktree untouched" || fail "other-branch worktree was modified"

  repo=$(setup_repo "sync-none")
  git -C "$repo" checkout --detach -q >/dev/null 2>&1
  out=$(_w_sync "$repo" "$TEST_ROOT/sync-none-worktrees" 2>&1); rc=$?
  assert_exit_code "no main worktree: exit 0" 0 "$rc"
  assert_contains "no main worktree: fetch only" "$out" "fetched only"

  repo=$(_sync_fixture "sync-nobranch" unmoved); wts="$TEST_ROOT/sync-nobranch-worktrees"
  git -C "$TEST_ROOT/sync-nobranch-bare.git" branch -m main trunk >/dev/null 2>&1
  git -C "$TEST_ROOT/sync-nobranch-bare.git" symbolic-ref HEAD refs/heads/trunk >/dev/null 2>&1
  out=$(_w_sync "$repo" "$wts" 2>&1); rc=$?
  assert_exit_code "missing origin/<default>: exit 2" 2 "$rc"
  assert_contains "missing origin/<default> message" "$out" "does not exist after fetch"

  repo=$(_sync_fixture "sync-offline"); wts="$TEST_ROOT/sync-offline-worktrees"
  git -C "$repo" remote set-url origin "$TEST_ROOT/nowhere.git"
  _w_sync "$repo" "$wts" >/dev/null 2>&1; rc=$?
  assert_exit_code "fetch failure: exit 1" 1 "$rc"

  repo=$(setup_repo "sync-disp")
  git -C "$repo" checkout --detach -q >/dev/null 2>&1
  out=$(cd "$repo" && worktree sync 2>&1); rc=$?
  assert_exit_code "dispatcher: sync from main repo exit 0" 0 "$rc"
  assert_contains "dispatcher reaches _w_sync" "$out" "fetched only"
  out=$(cd "$repo" && worktree sync -h 2>&1); rc=$?
  assert_exit_code "dispatcher: sync -h exit 0" 0 "$rc"
  assert_contains "dispatcher: sync -h usage" "$out" "Usage: w sync"
  out=$(cd "$TEST_ROOT" && worktree sync 2>&1); rc=$?
  assert_exit_code "dispatcher: outside repo exit 1" 1 "$rc"
  assert_contains "dispatcher: outside repo message" "$out" "Not in a git repository"
  (cd "$repo" && worktree sync bogus >/dev/null 2>&1); rc=$?
  assert_exit_code "extra arg rejected via dispatcher" 1 "$rc"
}

# ── Run all tests ──────────────────────────────────────────────────

echo ""
echo "═══════════════════════════════════════════════"
echo "  w.zsh test suite"
echo "═══════════════════════════════════════════════"
echo ""

test_repo_info
test_base_branch
test_add_new_branch
test_add_existing_branch
test_add_already_exists
test_add_no_branch
test_cd
test_ls
test_ls_outside_worktree
test_rm
test_rm_wrong_confirm
test_help
test_subcommand_help
test_load_config_profile_matching
test_load_config_first_match_wins
test_load_config_no_match_no_default
test_load_config_missing_file
test_load_config_comments_and_whitespace
test_setup_runs_commands
test_add_from_worktree_uses_base
test_not_in_repo
test_dev_no_config
test_dev_no_tmux
test_shortcut_syntax
test_slash_branches
test_repo_name_from_url
test_clone_bare
test_clone_with_branch
test_clone_no_url
test_clone_already_exists
test_clone_help
test_resolve_branch_url
test_add_branch_tree_url
test_add_slash_branch_tree_url
test_shortcut_tree_url
test_resolve_pr_url
test_add_remote_branch_tracking
test_add_remote_branch_upstream
test_add_remote_branch_message
test_add_pr_url_no_gh
test_shortcut_pr_url_no_gh
test_add_help_pr_url
test_help_pr_url_entry
test_bootstrap_deps
test_dep_dirs_toml
test_cd_failure
test_sync

# ── Summary ────────────────────────────────────────────────────────

# Recount from results file (subshell-safe)
PASS=0
FAIL=0
ERRORS=()
while IFS= read -r result_line; do
  if [[ "$result_line" == "PASS" ]]; then
    (( PASS++ ))
  elif [[ "$result_line" == FAIL:* ]]; then
    (( FAIL++ ))
    ERRORS+=("${result_line#FAIL:}")
  fi
done < "$RESULTS_FILE"

echo ""
echo "═══════════════════════════════════════════════"
printf "  Results: %d passed, %d failed\n" "$PASS" "$FAIL"
echo "═══════════════════════════════════════════════"

if (( FAIL > 0 )); then
  echo ""
  echo "Failures:"
  for err in "${ERRORS[@]}"; do
    echo "  • $err"
  done
  echo ""
  exit 1
fi

echo ""
exit 0
