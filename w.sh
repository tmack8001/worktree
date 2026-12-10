#!/usr/bin/env sh
# worktree — git worktree helper (POSIX sh)
# Worktrees go in ../<repo-name>-worktrees/<branch>
#
# Usage:
#   worktree clone <repo> [branch]  clone a repo headless & optionally add worktree
#   worktree add <branch>           create worktree & cd into it
#   worktree <branch>               cd into worktree or create it
#   worktree rm  [<branch>]         remove worktree
#   worktree ls  [--all]            list worktrees
#   worktree cd  <branch>           cd into existing worktree
#   worktree sync                   fast-forward the default-branch worktree to origin
#   worktree dev [<branch>]         launch tmux dev session from .worktree.toml
#   worktree                        interactive switcher (fzf, current repo)
#   worktree --all                  interactive switcher (fzf, all repos)
#
# Aliases w and wt are set up by default. Set WORKTREE_NO_ALIASES=1 to skip.
#
# Config-driven scaffolding:
#   Place a .worktree.toml in your repo root to define post-creation
#   hooks and tmux dev sessions. See 'worktree dev --help' for details.
#   The config can be .gitignored (personal) or committed (team).

# ── Repo info ──────────────────────────────────────────────────────

_w_repo_info() {
  toplevel=''
  toplevel=$(git rev-parse --show-toplevel 2>/dev/null) || {
    toplevel=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    toplevel="${toplevel%/.git}"
  }

  if [ -z "$toplevel" ]; then
    echo "Not in a git repository" >&2
    return 1
  fi

  common_dir=''
  common_dir=$(git -C "$toplevel" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  case "$common_dir" in
    */.git) W_MAIN_REPO="${common_dir%/.git}" ;;
    *)      W_MAIN_REPO="$toplevel" ;;
  esac

  repo_name=''
  repo_name=$(basename "$W_MAIN_REPO")
  parent=''
  parent=$(dirname "$W_MAIN_REPO")
  W_WORKTREES_DIR="${parent}/${repo_name}-worktrees"
}

# ── Helpers ────────────────────────────────────────────────────────

_w_repo_name_from_url() (
  url="$1"
  name=''
  name=$(basename "$url")
  name="${name%.git}"
  printf '%s' "$name"
)

# Return the last two path segments: parent/name
_w_short_path() (
  p="$1"
  name='' parent=''
  name="${p##*/}"
  parent="${p%/*}"
  parent="${parent##*/}"
  printf '%s/%s' "$parent" "$name"
)

_w_trim() {
  # strip leading whitespace (positional parameters only: no variables to leak)
  set -- "${1#"${1%%[! 	]*}"}"
  # strip trailing whitespace
  printf '%s' "${1%"${1##*[! 	]}"}"
}

# Print the top directory of the worktree containing the current directory,
# if that worktree lives under the worktrees dir $1; fail otherwise.
_w_current_worktree_path() (
  top=''
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
  case "$top" in
    "$1"/?*) printf '%s' "$top" ;;
    *)       return 1 ;;
  esac
)

# Print the branch checked out in worktree $1, as git records it (so a branch
# with slashes is kept whole). Fail when HEAD is detached or not a branch.
_w_worktree_branch() (
  ref=''
  ref=$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null) || return 1
  case "$ref" in
    refs/heads/?*) printf '%s' "${ref#refs/heads/}" ;;
    *)             return 1 ;;
  esac
)

# Print directory $1 as a physical path (symlinks resolved); fail if it is not
# a directory. A user's `cd` wrapper or CDPATH must not add output to the path.
_w_physdir() (
  unset -f cd 2>/dev/null
  CDPATH=''
  cd -- "$1" >/dev/null 2>&1 && pwd -P
)

# Print the worktree that has branch $2 checked out, as git records it in
# `git worktree list --porcelain` for repo $1 (never a path built from the
# branch name: a worktree's directory need not match its branch). The path is
# checked to be a worktree of the same repository with that branch checked
# out, and printed physical (symlinks resolved). $3 is the worktrees dir: a
# worktree outside it is not ours to touch (same rule as the no-branch form).
# Fails with 1 when no worktree has the branch, with 2 (printing its path)
# when only the main working tree has it, and with 3 (printing its path) when
# the worktree is not under $3, and with 4 (printing the path git records) when
# git lists the branch in a worktree that is missing or fails those checks (e.g.
# a deleted directory not yet pruned).
_w_branch_worktree_path() (
  repo="$1" branch="$2" wtdir="${3:-}" wt='' rc=0 top='' common='' phys='' base=''
  wt=$(git -C "$repo" worktree list --porcelain 2>/dev/null | W_REF="refs/heads/$branch" awk '
    /^worktree / { wt = substr($0, 10); n++; next }
    $0 == "branch " ENVIRON["W_REF"] { print wt; rc = (n == 1) ? 2 : 0; found = 1; exit }
    END { if (!found) exit 1; exit rc }') || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s' "$wt"; return "$rc"; }
  [ -n "$wt" ] && [ -d "$wt" ] || { printf '%s' "$wt"; return 4; }
  top=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) || { printf '%s' "$wt"; return 4; }
  phys=$(_w_physdir "$wt") || { printf '%s' "$wt"; return 4; }
  [ "$(_w_physdir "$top")" = "$phys" ] || { printf '%s' "$wt"; return 4; }
  [ "$(_w_worktree_branch "$wt")" = "$branch" ] || { printf '%s' "$wt"; return 4; }
  common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { printf '%s' "$wt"; return 4; }
  [ "$(_w_physdir "$common")" = "$(_w_physdir "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)")" ] || { printf '%s' "$wt"; return 4; }
  printf '%s' "$phys"
  if [ -n "$wtdir" ]; then
    base=$(_w_physdir "$wtdir") || return 3
    case "$phys" in
      "$base"/?*) ;;
      *) return 3 ;;
    esac
  fi
  return 0
)

# Find the worktree for an EXISTING checkout of branch $2 in repo $1, for
# commands that switch to it (w cd, w <branch>, w add). Prints the directory
# and succeeds when git has the branch checked out in a worktree or in the
# main working tree (saying so for the latter, and then returning 2 instead of
# 0). Fails with 1, printing
# nothing, when no worktree has it (the caller may then create one), and with
# 3 after printing why to stderr when git lists it somewhere unusable.
_w_switch_target() (
  dest='' rc=0
  dest=$(_w_branch_worktree_path "$1" "$2") || rc=$?
  case $rc in
    0) printf '%s' "$dest" ;;
    2) if [ -d "$dest" ]; then
         echo "↩️  Branch '$2' is checked out in the main working tree — switching to $dest" >&2
         printf '%s' "$dest"
         return 2
       else
         echo "Branch '$2' is checked out in the main working tree ($dest), which is not a directory" >&2
         return 3
       fi ;;
    1) return 1 ;;
    *) echo "git lists branch '$2' as checked out in $dest, which is not a usable worktree of this repository (see: git worktree list; git worktree prune)" >&2
       return 3 ;;
  esac
)

# ── tmux session names ─────────────────────────────────────────────
#
# tmux does not store every session name as given, and how depends on the
# version (checked with tmux 2.1, 2.6, 2.9a, 3.0a, 3.2a, 3.3a, 3.4, 3.5a and
# 3.8): '.' and ':' are refused (2.1 to 3.0a), stored as '_' (3.2a to 3.5a)
# or kept (3.8), and in a target they split the session from the window and
# pane; '\', '$', control and non-ASCII bytes are escaped or replaced; '#'
# starts a format that new-session expands (2.9a on, not 2.6: `#S`, `#{...}`,
# `##`; 3.8 also drops a trailing '#'); and an argument ending in ';' is a
# command separator. A target like `=repo-v1.2` can then name no session, so
# the name used for new-session and every later target must be one tmux
# stores unchanged. _w_tmux_name makes it one: '.' and ':' become '_' as tmux
# does, and so does every other byte that is not printable ASCII or is one of
# \ $ # ;.
# That last mapping merges names tmux keeps apart (two branches of three CJK
# characters would both become `_________`, `a#b` and `a_b` both `a_b`), and a
# merged name would attach or kill the other branch's session. So when such a
# byte was replaced, the cksum of the original name is appended: distinct
# names stay distinct.

_w_tmux_name() (
  name='' plain=''
  name=$(printf '%s' "$1" | LC_ALL=C tr -c '\040-\042\045-\055\057-\071\074-\133\135-\176' '_')
  plain=$(printf '%s' "$1" | LC_ALL=C tr '.:' '__')
  if [ "$name" != "$plain" ]; then
    name="$name-$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
  fi
  printf '%s' "$name"
)

# A directory for tmux's -c, which tmux expands as a format (every version
# checked: `#S`, `#{...}`, `##`) and, ending in ';', takes as a command
# separator: '#' is doubled, and a trailing ';' gets a '/' after it.
_w_tmux_dir() (
  d=$(printf '%sx' "$1" | sed 's/#/##/g'); d=${d%x}
  case "$d" in *\;) d="$d/" ;; esac
  printf '%s' "$d"
)

# The tmux session for a worktree: the profile's `session` override if given,
# else <repo basename>-<branch with / as ->, made tmux-safe.
_w_session_name() (
  repo="$1" branch="$2" override="${3:-}"
  if [ -z "$override" ]; then
    override="$(basename "$repo")-$(printf '%s' "$branch" | tr '/' '-')"
  fi
  _w_tmux_name "$override"
)

# The session `w dev` uses for branch $2 of repo $1: the `session` of the
# profile .worktree.toml matches for the branch (the same lookup as w dev),
# else the default. Only w rm calls this (it has to load the config itself);
# w dev has the profile loaded already and calls _w_session_name with the
# profile's `session`. Both end in _w_session_name with that same value, so
# w rm kills the session w dev made.
_w_profile_session_name() (
  _w_load_config "$1/.worktree.toml" "$2" >/dev/null 2>&1 || :
  _w_session_name "$1" "$2" "$(_w_cfg_get session)"
)

# ── GitHub URL resolution ──────────────────────────────────────────

# Detect if a string is a GitHub branch tree URL and extract the branch name.
# Supports:
#   https://github.com/owner/repo/tree/<branch>
#   With or without trailing slash; branch may contain slashes (e.g. feat/foo)
# Returns 0 and prints the branch name on success, returns 1 if not a tree URL.
_w_resolve_branch_url() (
  input="$1"

  # Strip trailing slash
  normalized="${input%/}"

  # Match https://github.com/<owner>/<repo>/tree/<anything>
  case "$normalized" in
    https://github.com/*/*/tree/*)
      # Extract everything after /tree/
      after_tree="${normalized#https://github.com/*/*/tree/}"
      if [ -n "$after_tree" ]; then
        printf '%s' "$after_tree"
        return 0
      fi
      ;;
    http://github.com/*/*/tree/*)
      after_tree="${normalized#http://github.com/*/*/tree/}"
      if [ -n "$after_tree" ]; then
        printf '%s' "$after_tree"
        return 0
      fi
      ;;
  esac

  return 1
)

# Detect if a string is a GitHub PR URL and resolve it to a branch name.
# Supports:
#   https://github.com/owner/repo/pull/123
#   https://github.com/owner/repo/pulls/123
#   With or without trailing slash
# Returns 0 and prints the branch name on success, 1 if not a PR URL, and
# 2 if it is a PR URL but gh is missing or could not resolve it.
#
# gh is invoked as "${GITHUB_CMD:-${GH_CMD:-gh}}" (GITHUB_CMD, else GH_CMD,
# else plain gh; an empty value counts as unset). The value is a command line
# and is split into words, so GITHUB_CMD="ghid --some-flag" works.
_w_gh_cmd() {
  printf '%s' "${GITHUB_CMD:-${GH_CMD:-gh}}"
}

_w_resolve_pr_url() (
  input="$1"

  # Strip trailing slash for matching
  normalized="${input%/}"

  # Match GitHub PR URL patterns using case (POSIX-compatible)
  case "$normalized" in
    http://github.com/*/pull/[0-9]*|\
    http://github.com/*/pulls/[0-9]*|\
    https://github.com/*/pull/[0-9]*|\
    https://github.com/*/pulls/[0-9]*)
      ;;
    *)
      return 1
      ;;
  esac

  # Normalize /pulls/ to /pull/ for gh CLI
  url=''
  case "$normalized" in
    */pulls/*)
      # Replace /pulls/ with /pull/
      url="${normalized%%/pulls/*}/pull/${normalized##*/pulls/}"
      ;;
    *)
      url="$normalized"
      ;;
  esac

  # owner/repo from the URL, passed as an explicit -R so an identity-selecting
  # wrapper (GITHUB_CMD / GH_CMD) resolves deterministically.
  slug='' owner='' name=''
  slug="${url#*://github.com/}"
  owner="${slug%%/*}"
  slug="${slug#*/}"
  name="${slug%%/*}"

  # The gh command line: GITHUB_CMD, else GH_CMD, else gh (empty = unset).
  # shellcheck disable=SC2046 # split on purpose: the value is a command line
  set -- $(_w_gh_cmd)
  if [ $# -eq 0 ] || ! command -v "$1" >/dev/null 2>&1; then
    echo "gh CLI not installed — '${1:-gh}' not found. Install gh (brew install gh) or set GITHUB_CMD / GH_CMD" >&2
    return 2
  fi

  branch=''
  branch=$("$@" pr view "$url" -R "$owner/$name" --json headRefName --jq '.headRefName' 2>/dev/null)
  if [ -z "$branch" ]; then
    echo "Failed to resolve PR URL: $url" >&2
    return 2
  fi

  printf '%s' "$branch"
  return 0
)

# ── Base branch resolution ─────────────────────────────────────────

_w_base_branch() (
  repo="$1"
  config_file="$repo/.worktree.toml"

  if [ -f "$config_file" ]; then
    line='' val=''
    while IFS= read -r line; do
      # strip comments
      line="${line%%#*}"
      line=$(_w_trim "$line")
      # stop at first section header
      case "$line" in
        \[*) break ;;
      esac
      case "$line" in
        base_branch*=*)
          val="${line#*=}"
          val=$(_w_trim "$val")
          val="${val#\"}"
          val="${val%\"}"
          printf '%s' "$val"
          return 0
          ;;
      esac
    done < "$config_file"
  fi

  remote_head=''
  remote_head=$(git -C "$repo" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)
  if [ -n "$remote_head" ]; then
    printf '%s' "${remote_head##refs/remotes/origin/}"
    return 0
  fi

  for candidate in main master; do
    if git -C "$repo" show-ref --verify --quiet "refs/heads/$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done

  printf 'HEAD'
)

# ── TOML config parser (minimal, POSIX sh) ─────────────────────────
#
# The parsed config is held in shell variables, never in files, so nothing is
# created that an interrupted parse could leave behind and no trap is needed.
# sh has no arrays, so a list is a string with one entry per line, each line
# ending in a newline (a value is one config line, so it holds no newline):
#   W_CFG_PROFILE     name of the matched profile
#   W_CFG_KV          the profile's own key=value lines (session, dep_dirs, ...)
#   W_CFG_SETUP       setup `run` commands
#   W_CFG_PRE         pre `run` commands
#   W_CFG_WIN_COUNT   number of windows
#   W_CFG_WIN_NAMES   window names: line i is window i (may be empty)
#   W_CFG_WIN_DIRS    window dirs, likewise
#   W_CFG_WIN_CMDS    window `run` commands, likewise
# A failed load leaves them all empty (W_CFG_WIN_COUNT 0). They are only set
# inside the `worktree` subshell, so none reaches the user's shell.

_w_load_config() {
  config_file="$1" branch="$2"

  W_CFG_PROFILE='' W_CFG_KV='' W_CFG_SETUP='' W_CFG_PRE=''
  W_CFG_WIN_COUNT=0 W_CFG_WIN_NAMES='' W_CFG_WIN_DIRS='' W_CFG_WIN_CMDS=''
  [ -f "$config_file" ] || return 1

  # First pass: find matching profile
  line='' current_profile='' matched_profile="" p='' patterns=''
  while IFS= read -r line; do
    line="${line%%#*}"
    line=$(_w_trim "$line")
    [ -z "$line" ] && continue

    case "$line" in
      \[profile.*)
        current_profile="${line#\[profile.}"
        current_profile="${current_profile%\]}"
        ;;
      branches*=*)
        if [ -z "$matched_profile" ] && [ -n "$current_profile" ]; then
          patterns="${line#*=}"
          patterns=$(_w_trim "$patterns")
          patterns="${patterns#\"}"
          patterns="${patterns%\"}"
          # split on comma and test each glob
          IFS_SAVE="$IFS"
          IFS=","
          for p in $patterns; do
            IFS="$IFS_SAVE"
            p=$(_w_trim "$p")
            # POSIX case for glob matching
            # shellcheck disable=SC2254 # p is a glob from `branches =`: match it as a pattern
            case "$branch" in
              $p) matched_profile="$current_profile"; break ;;
            esac
            IFS=","
          done
          IFS="$IFS_SAVE"
        fi
        ;;
    esac
  done < "$config_file"

  # Fall back to default profile
  if [ -z "$matched_profile" ]; then
    if grep -q '^\[profile\.default\]' "$config_file" 2>/dev/null; then
      matched_profile="default"
    else
      return 1
    fi
  fi

  # Second pass: parse matched profile. The fields of the window being read
  # are kept in win_* and appended to the window lists when its table ends
  # (at the next section header or at the end of the file).
  reading=0 in_window="" key='' val='' win_open=0 win_name='' win_dir='' win_cmd=''
  current_profile=""

  while IFS= read -r line; do
    line="${line%%#*}"
    line=$(_w_trim "$line")
    [ -z "$line" ] && continue

    case "$line" in
      \[*)
        if [ "$win_open" -eq 1 ]; then
          _w_cfg_add_window "$win_name" "$win_dir" "$win_cmd"
          win_open=0
        fi ;;
    esac

    case "$line" in
      \[\[profile.*\.setup\]\])
        current_profile="${line#\[\[profile.}"
        current_profile="${current_profile%.setup\]\]}"
        in_window=""; reading=0
        [ "$current_profile" = "$matched_profile" ] && { reading=1; in_window="setup"; }
        continue ;;
      \[\[profile.*\.pre\]\])
        current_profile="${line#\[\[profile.}"
        current_profile="${current_profile%.pre\]\]}"
        in_window=""; reading=0
        [ "$current_profile" = "$matched_profile" ] && { reading=1; in_window="pre"; }
        continue ;;
      \[\[profile.*\.windows\]\])
        current_profile="${line#\[\[profile.}"
        current_profile="${current_profile%.windows\]\]}"
        in_window=""; reading=0
        if [ "$current_profile" = "$matched_profile" ]; then
          reading=1; in_window="window"
          win_open=1 win_name='' win_dir='' win_cmd=''
        fi
        continue ;;
      \[profile.*)
        current_profile="${line#\[profile.}"
        current_profile="${current_profile%\]}"
        in_window=""; reading=0
        [ "$current_profile" = "$matched_profile" ] && reading=1
        continue ;;
      \[*)
        reading=0; in_window=""
        continue ;;
    esac

    [ "$reading" = "0" ] && continue

    case "$line" in
      *=*)
        key="${line%%=*}"
        key=$(_w_trim "$key")
        val="${line#*=}"
        val=$(_w_trim "$val")
        val="${val#\"}"
        val="${val%\"}"

        case "$in_window" in
          setup)
            [ "$key" = "run" ] && W_CFG_SETUP="$W_CFG_SETUP$val
" ;;
          pre)
            [ "$key" = "run" ] && W_CFG_PRE="$W_CFG_PRE$val
" ;;
          window)
            case "$key" in
              name) win_name="$val" ;;
              dir)  win_dir="$val" ;;
              run)  win_cmd="$val" ;;
            esac ;;
          *)
            W_CFG_KV="$W_CFG_KV$key=$val
" ;;
        esac
        ;;
    esac
  done < "$config_file"

  [ "$win_open" -eq 1 ] && _w_cfg_add_window "$win_name" "$win_dir" "$win_cmd"

  W_CFG_PROFILE="$matched_profile"
  return 0
}

# Append one window (name, dir, run command; each may be empty).
_w_cfg_add_window() {
  W_CFG_WIN_COUNT=$((W_CFG_WIN_COUNT + 1))
  W_CFG_WIN_NAMES="$W_CFG_WIN_NAMES$1
"
  W_CFG_WIN_DIRS="$W_CFG_WIN_DIRS$2
"
  W_CFG_WIN_CMDS="$W_CFG_WIN_CMDS$3
"
}

# Read a key from the matched profile (the first value given for it).
_w_cfg_get() (
  kv=''
  while IFS= read -r kv; do
    case "$kv" in
      "$1="*) printf '%s\n' "${kv#*=}"; return 0 ;;
    esac
  done <<EOF
${W_CFG_KV:-}
EOF
  return 0
)

# Print line $2 (1-based) of the newline-separated list $1.
_w_cfg_nth() (
  printf '%s' "$1" | sed -n "${2}p"
)

# ── Repo-command opt-in ────────────────────────────────────────────
#
# .worktree.toml lives in the repository, so a committed config can carry
# commands written by anyone who can push to it. The setup, pre and window
# `run` commands are therefore NOT executed unless the user opts in by setting
# WORKTREE_ALLOW_REPO_COMMANDS=1 (exactly "1"). Without it, the commands are
# listed so they can be reviewed, and everything else (worktree creation,
# dependency bootstrap, tmux windows) still happens.

_w_repo_commands_allowed() {
  [ "${WORKTREE_ALLOW_REPO_COMMANDS:-}" = "1" ]
}

# _w_repo_commands_skipped <kind> <newline-separated commands>
_w_repo_commands_skipped() (
  kind="$1" list="$2" n=0 cmd=''
  while IFS= read -r cmd; do
    [ -n "$cmd" ] && n=$((n + 1))
  done <<EOF
$list
EOF
  [ "$n" -gt 0 ] || return 0
  echo "  ⚠️  Not running $n $kind command(s) from .worktree.toml:"
  while IFS= read -r cmd; do
    [ -z "$cmd" ] && continue
    echo "      $cmd"
  done <<EOF
$list
EOF
  echo "     Repo commands are off by default. Review them, then re-run with"
  echo "     WORKTREE_ALLOW_REPO_COMMANDS=1 to allow them."
)

# ── Scaffolding & tmux ─────────────────────────────────────────────

_w_run_setup() {
  dest="$1" repo="$2" branch="$3"
  config_file="$repo/.worktree.toml"

  _w_load_config "$config_file" "$branch" || return 0

  echo "📋 Matched profile: $W_CFG_PROFILE"

  if ! _w_repo_commands_allowed; then
    _w_repo_commands_skipped setup "$W_CFG_SETUP"
    return 0
  fi

  cmd=''
  while IFS= read -r cmd; do
    [ -z "$cmd" ] && continue
    echo "  🔧 $cmd"
    (cd "$dest" && eval "$cmd")
  done <<EOF
$W_CFG_SETUP
EOF
}

# ── Dependency bootstrap ───────────────────────────────────────────
#
# Copy the main repo's installed dependency dirs (node_modules, vendor, …)
# into a freshly-created worktree. These are typically gitignored, so
# `git worktree add` never populates them — a new worktree can't build or
# test until they exist. We clone them with copy-on-write where the
# filesystem supports it (APFS clonefile / reflink) so it's near-instant
# and shares disk blocks until something writes. We clone rather than
# symlink so a later install in the worktree can't corrupt the main repo.
#
# Which dirs get cloned (see _w_resolve_dep_dirs):
#   base  = top-level dep_dirs in .worktree.toml, if set  (REPLACES the
#           built-in node_modules + vendor); otherwise the built-in defaults
#   final = base + matched [profile.X] dep_dirs           (the profile EXTENDS)
# So a top-level dep_dirs defines the repo's base set, and each profile adds
# to it for its own branches (fe/*, be/*, …).
#
#   WORKTREE_NO_DEP_BOOTSTRAP=1   disable entirely
#   WORKTREE_DEP_DIRS="a b c"     imperative override — replaces the whole set
#
# The built-in list is limited to *relocatable* dep dirs. Python venvs are
# NOT relocatable (activate scripts + shebangs hardcode the path) and are
# intentionally excluded — add them via a dep_dirs key or WORKTREE_DEP_DIRS
# only if you know your venv tolerates a move.

# Copy src → dest using the fastest method the platform supports.
_w_cp_deps() (
  case "$1" in
    reflink)   cp -a --reflink=auto "$2" "$3" 2>/dev/null ;;
    clonefile) cp -Rc "$2" "$3" 2>/dev/null ;;
    *)         cp -R "$2" "$3" 2>/dev/null ;;
  esac
)

# Read a top-level (outside any [profile]) dep_dirs value from a config file.
_w_top_dep_dirs() (
  cfg="$1" line='' val=''
  [ -f "$cfg" ] || return 1
  while IFS= read -r line; do
    line="${line%%#*}"
    line=$(_w_trim "$line")
    case "$line" in
      \[*) break ;;                          # stop at first section header
    esac
    case "$line" in
      dep_dirs*=*)
        val="${line#*=}"
        val=$(_w_trim "$val")
        val="${val#\"}"
        val="${val%\"}"
        printf '%s' "$val"
        return 0 ;;
    esac
  done < "$cfg"
  return 1
)

# Resolve the effective dependency-dir list for a branch (space-separated).
# WORKTREE_DEP_DIRS replaces everything; otherwise built-ins + top-level
# dep_dirs + matched-profile dep_dirs, deduplicated (order preserved).
_w_resolve_dep_dirs() (
  repo="$1" branch="$2"

  if [ -n "${WORKTREE_DEP_DIRS:-}" ]; then
    printf '%s' "$WORKTREE_DEP_DIRS"
    return 0
  fi

  cfg="$repo/.worktree.toml" top="" prof='' dirs=''
  [ -f "$cfg" ] && top=$(_w_top_dep_dirs "$cfg")

  # A top-level dep_dirs REPLACES the built-in defaults; otherwise use them.
  if [ -n "$top" ]; then
    dirs="$top"
  else
    dirs="node_modules vendor"
  fi

  # The matched profile's dep_dirs (if any) extends the base set.
  if [ -f "$cfg" ] && _w_load_config "$cfg" "$branch" 2>/dev/null; then
    prof=$(_w_cfg_get dep_dirs)
    [ -n "$prof" ] && dirs="$dirs $prof"
  fi

  # dedupe, preserving first-seen order (no case-pattern expansion)
  out="" d='' e='' found=''
  for d in $dirs; do
    found=0
    for e in $out; do
      [ "$d" = "$e" ] && { found=1; break; }
    done
    [ "$found" -eq 0 ] && out="$out $d"
  done
  printf '%s' "${out# }"
)

_w_bootstrap_deps() (
  repo="$1" dest="$2" branch="${3:-}"

  [ -n "${WORKTREE_NO_DEP_BOOTSTRAP:-}" ] && return 0

  # A bare main repo has no working tree to copy deps from.
  [ "$(git -C "$repo" rev-parse --is-bare-repository 2>/dev/null)" = "true" ] && return 0

  dep_dirs=''
  dep_dirs=$(_w_resolve_dep_dirs "$repo" "$branch")
  [ -n "$dep_dirs" ] || return 0

  # Pick the fastest copy the filesystem / coreutils supports.
  cp_method="plain" _t1='' _t2=''
  if cp --version 2>/dev/null | grep -q 'GNU coreutils'; then
    cp_method="reflink"                       # Linux: reflink where possible
  else
    _t1=$(mktemp "${TMPDIR:-/tmp}/w-cptest.XXXXXX" 2>/dev/null) || _t1=""
    if [ -n "$_t1" ]; then
      _t2="${_t1}.clone"
      cp -c "$_t1" "$_t2" 2>/dev/null && cp_method="clonefile"   # APFS clonefile
      rm -f "$_t1" "$_t2" 2>/dev/null
    fi
  fi

  # Build a find predicate:  ( -name node_modules -o -name vendor )
  first=1 name=''
  set --
  for name in $dep_dirs; do
    if [ "$first" -eq 1 ]; then
      set -- -name "$name"; first=0
    else
      set -- "$@" -o -name "$name"
    fi
  done
  [ "$first" -eq 1 ] && return 0

  # Find each dep dir at any depth; -prune so we never descend into one
  # (skips nested node_modules and keeps it fast).
  count=0 src='' rel='' target=''
  while IFS= read -r src; do
    [ -z "$src" ] && continue
    rel="${src#"$repo"/}"
    [ "$rel" = "$src" ] && continue           # not under repo (shouldn't happen)
    target="$dest/$rel"
    [ -e "$target" ] && continue              # worktree already has it
    mkdir -p "$(dirname "$target")"
    if _w_cp_deps "$cp_method" "$src" "$target"; then
      echo "  📦 deps: $rel"
      count=$((count + 1))
    fi
  done <<EOF
$(find "$repo" -type d '(' "$@" ')' -prune -print 2>/dev/null)
EOF

  [ "$count" -gt 0 ] && echo "  ✅ $count dependency dir(s) cloned into worktree"
  return 0
)

_w_dev() (
  dest="$1" branch="$2" repo="$3"
  config_file="$repo/.worktree.toml"

  if ! command -v tmux >/dev/null 2>&1; then
    echo "tmux not installed — install with: brew install tmux"
    return 1
  fi

  _w_load_config "$config_file" "$branch" || {
    echo "No .worktree.toml found or no matching profile for '$branch'"
    return 1
  }

  session_name=''
  session_name=$(_w_session_name "$repo" "$branch" "$(_w_cfg_get session)")

  if tmux has-session -t "=$session_name" 2>/dev/null; then
    echo "🔌 Reattaching to $session_name"
    tmux attach-session -t "=$session_name"
    return 0
  fi

  echo "🚀 Starting dev session: $session_name (profile: $W_CFG_PROFILE)"

  # Pre-launch commands (and window commands below) only run on opt-in
  allow=0
  _w_repo_commands_allowed && allow=1

  cmd=''
  if [ "$allow" -eq 1 ]; then
    while IFS= read -r cmd; do
      [ -z "$cmd" ] && continue
      echo "  ⚙️  $cmd"
      if ! (cd "$dest" && eval "$cmd"); then
        echo "  ❌ Failed — aborting session"
        return 1
      fi
    done <<EOF
$W_CFG_PRE
EOF
  else
    _w_repo_commands_skipped pre "$W_CFG_PRE"
    _w_repo_commands_skipped window "$W_CFG_WIN_CMDS"
  fi

  # Window 0: shell. Every window is targeted by the id tmux prints for it
  # (@N), never by name: a name from .worktree.toml may contain '.' or ':',
  # which split a `session:window.pane` target, or repeat another window's.
  shell_id=''
  # (fd 9 closed: the tmux server it starts would keep worktree's result
  # file, see worktree(), open for as long as it runs.)
  shell_id=$(tmux new-session -d -s "$session_name" -c "$(_w_tmux_dir "$dest")" -n "shell" -P -F '#{window_id}' 9>&-)
  case "$shell_id" in
    @*) ;;
    *) echo "  ❌ tmux did not report the new session's window — aborting session"
       return 1 ;;
  esac

  i=1
  while [ "$i" -le "$W_CFG_WIN_COUNT" ]; do
    wname='' wdir='' wcmd=''
    wname=$(_w_cfg_nth "$W_CFG_WIN_NAMES" "$i")
    wdir=$(_w_cfg_nth "$W_CFG_WIN_DIRS" "$i")
    wcmd=$(_w_cfg_nth "$W_CFG_WIN_CMDS" "$i")
    wname="${wname:-win${i}}"

    case "$wdir" in
      /*) : ;;
      ?*) wdir="$dest/$wdir" ;;
      *)  wdir="$dest" ;;
    esac

    echo "  🪟 $wname"
    wid=''
    wid=$(tmux new-window -t "=$session_name:" -n "$wname" -c "$(_w_tmux_dir "$wdir")" -P -F '#{window_id}')
    case "$wid" in
      @*)
        if [ -n "$wcmd" ] && [ "$allow" -eq 1 ]; then
          tmux send-keys -t "$wid" "$wcmd" Enter
        fi ;;
      *) echo "  ⚠️  tmux did not report window $wname: its command is not sent" ;;
    esac
    i=$((i + 1))
  done

  tmux select-window -t "$shell_id"
  tmux attach-session -t "=$session_name"
)

# ── Sync ───────────────────────────────────────────────────────────
# Fast-forward the default-branch worktree (located via git worktree list) to
# origin so local work is never based on a stale tree.
#
# Exit codes: 0 synced / already current / nothing to sync / main checkout
#               holds the default branch (fetched only, printed how to update)
#             1 fetch failed (offline) or bad usage
#             2 invariant breach (dirty with fast-forward pending, ahead/diverged,
#               off-branch, or no origin/<default>); nothing is discarded
_w_sync() (
  repo="$1" wts_dir="$2" arg="${3:-}"

  case "$arg" in
    ""|--help|-h) ;;
    *) echo "usage: w sync" >&2; return 1 ;;
  esac
  if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then
    cat <<'HELP'
Usage: w sync

Fetch origin and fast-forward the default-branch worktree (found via
`git worktree list`) with `git merge --ff-only`.

  - Never merge-commits, resets, or discards work.
  - If the worktree is already current, nothing is touched, even if dirty.
  - If a fast-forward is pending and the worktree is dirty, nothing is
    touched, not even stashed, and sync exits 2: commit or stash first.
  - If it is ahead of / diverged from origin or on another branch,
    nothing is touched (exit 2).
  - Ignored files are never overwritten by the fast-forward.
  - Only worktrees under <repo>-worktrees/ are updated. If the default
    branch is checked out elsewhere (the main repository itself, or a
    worktree added outside <repo>-worktrees/), that working tree is never
    touched: sync fetches, prints the command to update it by hand, and
    exits 0.
  - If it does not exist, only the fetch runs.
HELP
    return 0
  fi

  def=$(_w_base_branch "$repo")
  if [ -z "$def" ] || [ "$def" = "HEAD" ]; then
    echo "  ❌ Cannot resolve the default branch (set base_branch in .worktree.toml)" >&2
    return 1
  fi

  echo "📡 Fetching origin..."
  if ! ferr=$(git -C "$repo" fetch --prune origin 2>&1 >/dev/null); then
    echo "  ❌ Fetch failed:" >&2
    [ -n "$ferr" ] && printf '%s\n' "$ferr" | sed 's/^/     /' >&2
    return 1
  fi

  # Locate the default-branch worktree (main checkout or any linked one)
  dest="" line="" wt_path=""
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) wt_path="${line#worktree }" ;;
      "branch refs/heads/$def") dest="$wt_path"; break ;;
    esac
  done <<EOF_WT
$(git -C "$repo" worktree list --porcelain 2>/dev/null)
EOF_WT
  # Standard location holding another branch: report it instead of skipping
  if [ -z "$dest" ] && [ -e "$wts_dir/$def/.git" ]; then
    dest="$wts_dir/$def"
  fi
  if [ -z "$dest" ] || [ ! -d "$dest" ]; then
    echo "  ⏭  No worktree for '$def' — fetched only"
    return 0
  fi

  # Only worktrees under <repo>-worktrees/ are ever updated. The main
  # repository's own working tree is never touched.
  case "$dest" in
    "$wts_dir"/*) ;;
    *)
      echo "  ⏭  '$def' is checked out outside <repo>-worktrees/ ($dest) — fetched only, not updated"
      echo "     Update it yourself: git -C \"$dest\" merge --ff-only origin/$def"
      return 0 ;;
  esac

  cur=$(git -C "$dest" symbolic-ref --short -q HEAD)
  if [ "$cur" != "$def" ]; then
    echo "  ❌ $dest is on '${cur:-detached HEAD}', expected '$def' — not touched" >&2
    return 2
  fi

  if ! git -C "$dest" rev-parse -q --verify "refs/remotes/origin/$def" >/dev/null 2>&1; then
    echo "  ❌ origin/$def does not exist after fetch" >&2
    return 2
  fi

  ahead=$(git -C "$dest" rev-list --count "origin/$def..HEAD" 2>/dev/null)
  if [ "${ahead:-1}" != "0" ]; then
    echo "  ❌ $dest has commits not on origin/$def — not fast-forwarded, nothing touched" >&2
    echo "     Preserve them on a branch, then reset (sync does not do this for you):" >&2
    echo "       git -C \"$dest\" branch <branch> && git -C \"$dest\" reset --keep origin/$def" >&2
    echo "     then: w <branch>   (commits stay safe on <branch>)" >&2
    return 2
  fi

  behind=$(git -C "$dest" rev-list --count "HEAD..origin/$def" 2>/dev/null)
  if [ "${behind:-0}" = "0" ]; then
    echo "  ✅ $def already current at $(git -C "$dest" rev-parse --short HEAD)"
    return 0
  fi

  # A fast-forward is pending. A dirty tree is never stashed or reset:
  # report and stop.
  if [ -n "$(git -C "$dest" status --porcelain)" ]; then
    echo "  ❌ $dest has uncommitted or untracked changes and is behind origin/$def — not fast-forwarded, nothing touched" >&2
    echo "     Commit or stash them yourself, then run: w sync" >&2
    return 2
  fi

  if git -C "$dest" merge --ff-only --no-overwrite-ignore "origin/$def" >/dev/null 2>&1; then
    echo "  ✅ $def is at $(git -C "$dest" rev-parse --short HEAD)"
  else
    echo "  ❌ Fast-forward of $def failed" >&2
    return 2
  fi
)


# ── Core commands ──────────────────────────────────────────────────
#
# POSIX sh has no `local`, so worktree runs each command in a subshell
# (_w_main) and helpers that only print are subshell functions too: nothing
# they assign reaches the calling shell. The one effect the caller must see,
# the directory change, is written by _w_chdir to file descriptor 9 and
# applied here. The positional parameters are this function's only scratch
# storage, so it sets no variables either. _w_repo_info, _w_load_config and
# _w_run_setup stay brace functions because callers read what they set
# (W_MAIN_REPO, W_WORKTREES_DIR, the W_CFG_* config); they only ever run inside that
# subshell (or a test).
#
# Why a file at all: the directory has to come out of nested subshells, and a
# pipe (command substitution) would wait for every process that inherits its
# write end, such as a tmux server started by `w dev`, a detached `git gc` or
# a background setup command, so `worktree` would hang until they exit. So the
# temp file is opened twice (fd 9 to write, fd 8 to read back) and removed at
# once, before _w_main starts: from then on it has no name and nothing can be
# left behind, however the command ends (even killed), without a trap. Only
# the few steps between mktemp and that rm can leave it. The redirections are
# on a command group, so the caller's own fds 8 and 9 (if any) are restored
# afterwards, and the caller's traps are never touched.

worktree() {
  set -- "$(mktemp "${TMPDIR:-/tmp}/w-cd.XXXXXX" 2>/dev/null)" "$@"
  if [ -z "$1" ] || [ ! -f "$1" ]; then
    echo "worktree: cannot create a temp file in ${TMPDIR:-/tmp}" >&2
    return 1
  fi
  {
    rm -f "$1"
    # `&& ||` keeps a failing command from aborting here under `set -e`, so
    # the result is always read back.
    # An interrupt (Ctrl-C in the picker, a prompt or a setup command) ends the
    # subshell with 130/143/129 instead of killing it by the signal, which
    # would abort an interactive caller before it reads the result back.
    (
      _W_CD_FD=9; shift
      trap 'exit 130' INT
      trap 'exit 143' TERM
      trap 'exit 129' HUP
      _w_main "$@" 8<&-
    ) && set -- 0 || set -- "$?"
    set -- "rc=$1" "$(cat <&8)"
  } 8<"$1" 9>|"$1"
  # The group is skipped if its redirections could not be opened: $1 is then
  # still the temp file, not a status. `>|` opens it even under `set -C`.
  case "$1" in
    rc=*) ;;
    *) rm -f "$1"; echo "worktree: cannot open its temp file" >&2; return 1 ;;
  esac
  set -- "${1#rc=}" "$2"
  if [ -n "$2" ]; then
    cd "$2" || set -- 1 "$2"
  fi
  return "$1"
}

# cd into $1 and, inside `worktree`, record it (on fd 9) so the caller's
# shell follows. A command changes directory at most once.
_w_chdir() {
  cd "$1" || return
  if [ -n "${_W_CD_FD:-}" ]; then
    printf '%s' "$PWD" >&9
  fi
  return 0
}

_w_main() {
  case "${1:-}" in
    help|--help|-h) _w_help; return ;;
    clone)          _w_clone "${2:-}" "${3:-}"; return ;;
    --all)          _w_fzf_all; return ;;
  esac

  # Subcommand help needs no repository.
  case "${2:-}" in
    --help|-h)
      case "${1:-}" in
        add) _w_add "" "" "$2"; return ;;
        rm)  _w_rm "" "" "$2"; return ;;
        ls)  _w_ls "" "$2"; return ;;
        cd)  _w_cd "" "$2"; return ;;
        dev) _w_dev_cmd "" "" "$2"; return ;;
        sync) _w_sync "" "" "$2"; return ;;
      esac ;;
  esac

  W_MAIN_REPO='' W_WORKTREES_DIR=''
  if ! _w_repo_info 2>/dev/null; then
    case "${1:-}" in
      "")  _w_fzf_all; return ;;
      ls)  _w_ls "" "${2:-}"; return ;;
    esac
    echo "Not in a git repository" >&2
    return 1
  fi

  case "${1:-}" in
    add) _w_add "$W_MAIN_REPO" "$W_WORKTREES_DIR" "${2:-}" ;;
    rm)  _w_rm  "$W_MAIN_REPO" "$W_WORKTREES_DIR" "${2:-}" ;;
    ls)  _w_ls  "$W_MAIN_REPO" "${2:-}" ;;
    cd)  _w_cd  "$W_MAIN_REPO" "${2:-}" ;;
    dev) _w_dev_cmd "$W_MAIN_REPO" "$W_WORKTREES_DIR" "${2:-}" ;;
    sync) _w_sync "$W_MAIN_REPO" "$W_WORKTREES_DIR" "${2:-}" ;;
    "")  _w_fzf "$W_MAIN_REPO" "$W_WORKTREES_DIR" ;;
    *)   _w_go  "$W_MAIN_REPO" "$W_WORKTREES_DIR" "$1" ;;
  esac
}

# ── Aliases ────────────────────────────────────────────────────────
# Set WORKTREE_NO_ALIASES=1 before sourcing to skip these.

if [ -z "${WORKTREE_NO_ALIASES:-}" ]; then
  alias w='worktree'
  alias wt='worktree'
fi

_w_clone() (
  url="$1" branch="${2:-}"

  case "$url" in
    --help|-h)
      cat <<'EOF'
Usage: w clone <repo-url> [branch]

Clone a repository in worktree-ready (bare) mode and optionally
create a first worktree.

  - Clones <repo-url> as a bare repo at ./<name>
  - Sets up the worktrees directory at ./<name>-worktrees
  - If [branch] is given, creates a worktree for it immediately

Examples:
  w clone git@github.com:org/project.git
  w clone git@github.com:org/project.git fe/my-feature
EOF
      return 0 ;;
  esac

  [ -z "$url" ] && { echo "usage: w clone <repo-url> [branch]"; return 1; }

  name=''
  name=$(_w_repo_name_from_url "$url")
  bare_dir="$PWD/$name"
  wt_dir="$PWD/${name}-worktrees"

  if [ -d "$bare_dir" ]; then
    echo "📦 $name already exists at $bare_dir"
    return 1
  fi

  echo "📦 Cloning $name..."
  git clone --bare "$url" "$bare_dir" || { echo "  ❌ Clone failed"; return 1; }

  git -C "$bare_dir" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
  echo "  📡 Fetching remote refs..."
  git -C "$bare_dir" fetch origin >/dev/null 2>&1
  git -C "$bare_dir" remote set-head origin --auto >/dev/null 2>&1

  mkdir -p "$wt_dir"
  echo "  ✅ Ready — bare repo at $bare_dir"

  if [ -n "$branch" ]; then
    echo ""
    base=''
    base=$(_w_base_branch "$bare_dir")
    dest="$wt_dir/$branch"

    if git -C "$bare_dir" show-ref --verify --quiet "refs/heads/$branch" || \
       git -C "$bare_dir" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      echo "🌿 Creating worktree: $branch"
      git -C "$bare_dir" worktree add "$dest" "$branch"
    else
      echo "🌿 Creating worktree: $branch (from $base)"
      git -C "$bare_dir" worktree add -b "$branch" "$dest" "origin/$base" 2>/dev/null \
        || git -C "$bare_dir" worktree add -b "$branch" "$dest" "$base"
    fi

    if [ $? -eq 0 ]; then
      _w_chdir "$dest" || return 1
      # No-op for a bare clone (no working tree to copy from), kept for
      # symmetry so a non-bare source would still bootstrap.
      _w_bootstrap_deps "$bare_dir" "$dest" "$branch"
      if [ -f "$dest/.worktree.toml" ]; then
        _w_run_setup "$dest" "$bare_dir" "$branch"
      fi
    fi
  fi
)

_w_go() (
  repo="$1" wtdir="$2" branch="$3"

  # Resolve GitHub branch tree URLs to branch names
  resolved=''
  if resolved=$(_w_resolve_branch_url "$branch"); then
    echo "🔗 Resolved branch URL → $resolved"
    branch="$resolved"
  # Resolve GitHub PR URLs to branch names
  elif resolved=$(_w_resolve_pr_url "$branch"); then
    echo "🔗 Resolved PR → $resolved"
    branch="$resolved"
  elif [ $? -eq 2 ]; then
    # A PR URL that could not be resolved: stop, never use the URL as a name
    return 1
  fi

  # An existing checkout of the branch is wherever git has it; only a branch
  # with no worktree gets a new one (from _w_add).
  dest='' rc=0
  dest=$(_w_switch_target "$repo" "$branch") || rc=$?
  case $rc in
    0|2) _w_chdir "$dest" ;;
    1) _w_add "$repo" "$wtdir" "$branch" ;;
    *) return 1 ;;
  esac
)

_w_add() (
  repo="$1" wtdir="$2" branch="$3"

  case "$branch" in
    --help|-h)
      cat <<'EOF'
Usage: w add <branch>
       w add <github-pr-url>
       w add <github-branch-url>
       w <branch>

Create a new worktree and cd into it.

  - If <branch> is a GitHub PR URL, resolves the branch via gh CLI
    (runs $GITHUB_CMD, else $GH_CMD, else gh, so a gh wrapper can be used).
  - If <branch> is a GitHub branch tree URL, extracts the branch name.
  - If <branch> is already checked out (in a worktree wherever its directory
    is, or in the main working tree), just cd's into it.
  - If <branch> exists locally, checks it out in a new worktree.
  - If <branch> exists on origin, checks out the remote tracking branch.
  - If <branch> doesn't exist, creates a new branch based off the
    development branch (not your current HEAD).

If a .worktree.toml exists, the matching profile's setup commands run
after creation ONLY when WORKTREE_ALLOW_REPO_COMMANDS=1 is set; otherwise
they are listed and skipped.

Examples:
  w add feat/login
  w add https://github.com/org/repo/pull/42
  w add https://github.com/org/repo/tree/feat/my-branch
EOF
      return 0 ;;
  esac

  [ -z "$branch" ] && { echo "usage: w add <branch> (see w add --help)"; return 1; }

  # Resolve GitHub branch tree URLs to branch names
  resolved=''
  if resolved=$(_w_resolve_branch_url "$branch"); then
    echo "🔗 Resolved branch URL → $resolved"
    branch="$resolved"
  # Resolve GitHub PR URLs to branch names
  elif resolved=$(_w_resolve_pr_url "$branch"); then
    echo "🔗 Resolved PR → $resolved"
    branch="$resolved"
  elif [ $? -eq 2 ]; then
    # A PR URL that could not be resolved: stop, never use the URL as a name
    return 1
  fi

  # git refuses to check one branch out twice: if it is checked out already
  # (in a worktree wherever it is, or in the main working tree), switch there.
  dest='' rc=0
  dest=$(_w_switch_target "$repo" "$branch") || rc=$?
  case $rc in
    0) echo "↩️  Already exists — switching to $(_w_short_path "$dest")"
       _w_chdir "$dest"
       return ;;
    2) _w_chdir "$dest"
       return ;;
    1) ;;
    *) return 1 ;;
  esac

  # No worktree has the branch: create one at <worktrees>/<branch>, but never
  # in a path that is already taken (by another branch's worktree or anything
  # else).
  dest="$wtdir/$branch"
  # An empty directory (what `w rm fe/x` leaves as `fe`) is not a taken path;
  # rmdir refuses anything else, including a symlink; a name git rejects
  # (`..`) is never a path to remove.
  git check-ref-format "refs/heads/$branch" 2>/dev/null && rmdir "$dest" 2>/dev/null || :
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "$dest already exists but does not have branch '$branch' checked out (it may be a detached HEAD, another branch's worktree or not a worktree at all): not creating a worktree there"
    return 1
  fi

  mkdir -p "$wtdir"

  if git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
    echo "🌿 Creating worktree: $branch"
    git -C "$repo" worktree add "$dest" "$branch"
  else
    # Fetch from origin to ensure we have the latest refs
    echo "  📡 Fetching from origin..."
    git -C "$repo" fetch origin 2>/dev/null

    if git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      echo "🌿 Creating worktree: $branch (tracking origin/$branch)"
      git -C "$repo" worktree add --track -b "$branch" "$dest" "origin/$branch"
    else
      base=''
      base=$(_w_base_branch "$repo")
      echo "🌿 Creating worktree: $branch (new branch from $base)"
      git -C "$repo" worktree add -b "$branch" "$dest" "origin/$base" 2>/dev/null \
        || git -C "$repo" worktree add -b "$branch" "$dest" "$base"
    fi
  fi

  wt_ok=$?

  if [ "$wt_ok" -eq 0 ]; then
    _w_chdir "$dest" || return 1
    echo "  ✅ $(_w_short_path "$dest")"
    _w_bootstrap_deps "$repo" "$dest" "$branch"
  fi

  if [ "$wt_ok" -eq 0 ] && [ -f "$repo/.worktree.toml" ]; then
    _w_run_setup "$dest" "$repo" "$branch"
    if [ "${W_CFG_WIN_COUNT:-0}" -gt 0 ]; then
      echo ""
      echo "Run 'worktree dev' to launch tmux session."
    fi
  fi
)

_w_dev_cmd() (
  repo="$1" wtdir="$2" branch="$3"

  case "$branch" in
    --help|-h)
      cat <<'EOF'
Usage: w dev [<branch>]

Launch a tmux dev session defined by .worktree.toml in the repo root.

  - If no <branch> is given and you're inside a worktree, uses that one.
  - With a <branch>, the worktree git has it checked out in is used, but only
    if it is under <repo>-worktrees/.
  - The branch name is matched against profile `branches` globs.
  - First matching profile wins; falls back to [profile.default].
  - pre and window `run` commands execute only when
    WORKTREE_ALLOW_REPO_COMMANDS=1 is set; otherwise they are listed and
    skipped (the tmux windows are still created).

See worktree.toml.example for the full config format.
EOF
      return 0 ;;
  esac

  if [ ! -f "$repo/.worktree.toml" ]; then
    echo "No .worktree.toml found in $repo"
    return 1
  fi

  # Without a branch, use the worktree we are in: the branch git has checked
  # out there, never a guess from the directory name.
  dest=''
  if [ -z "$branch" ]; then
    dest=$(_w_current_worktree_path "$wtdir") || {
      echo "Not inside a worktree. Specify a branch: worktree dev <branch>"
      return 1
    }
    branch=$(_w_worktree_branch "$dest") || {
      echo "HEAD is detached in $dest (no branch). Check out a branch there first (git switch <branch>)"
      return 1
    }
  else
    # The worktree git has this branch checked out in, wherever it is.
    dest=$(_w_branch_worktree_path "$repo" "$branch" "$wtdir")
    case $? in
      0) ;;
      2) echo "Branch '$branch' is checked out in the main working tree ($dest), not in a worktree"
         return 1 ;;
      3) echo "Branch '$branch' is checked out in $dest, outside $wtdir; worktree only handles worktrees under $wtdir"
         return 1 ;;
      4) echo "git lists branch '$branch' as checked out in $dest, which is not a usable worktree of this repository (see: git worktree list; git worktree prune)"
         return 1 ;;
      *) echo "No worktree has branch '$branch' checked out (see: worktree ls)"
         return 1 ;;
    esac
  fi
  if [ ! -d "$dest" ]; then
    echo "No worktree at $dest"
    return 1
  fi

  _w_dev "$dest" "$branch" "$repo"
)

_w_rm() (
  repo="$1" wtdir="$2" branch="$3"

  case "$branch" in
    --help|-h)
      cat <<'EOF'
Usage: w rm [<branch>]

Remove a worktree and delete the branch.

  - If no <branch> is given and you're inside a worktree, uses that one.
  - With a <branch>, the worktree git has it checked out in is used, but only
    if it is under <repo>-worktrees/ (other worktrees are left alone).
  - You'll be asked to type the branch name to confirm.
  - Both the worktree and the local branch are deleted.
EOF
      return 0 ;;
  esac

  # Without a branch, use the worktree we are in: the branch git has checked
  # out there, never a guess from the directory name.
  dest=''
  if [ -z "$branch" ]; then
    dest=$(_w_current_worktree_path "$wtdir") || {
      echo "Not inside a worktree. Specify a branch: worktree rm <branch>"
      return 1
    }
    branch=$(_w_worktree_branch "$dest") || {
      echo "HEAD is detached in $dest (no branch), so it has no branch to remove. Remove the directory with: git worktree remove '$dest'"
      return 1
    }
  else
    # The worktree git has this branch checked out in, wherever it is.
    dest=$(_w_branch_worktree_path "$repo" "$branch" "$wtdir")
    case $? in
      0) ;;
      2) echo "Branch '$branch' is checked out in the main working tree ($dest), not in a worktree"
         return 1 ;;
      3) echo "Branch '$branch' is checked out in $dest, outside $wtdir; worktree only handles worktrees under $wtdir"
         return 1 ;;
      4) echo "git lists branch '$branch' as checked out in $dest, which is not a usable worktree of this repository (see: git worktree list; git worktree prune)"
         return 1 ;;
      *) echo "No worktree has branch '$branch' checked out (see: worktree ls)"
         return 1 ;;
    esac
  fi
  if [ ! -d "$dest" ]; then
    echo "No worktree at $dest"
    return 1
  fi

  # The session w dev made for this branch (profile `session` override
  # included).
  session_name='' default_session=''
  session_name=$(_w_profile_session_name "$repo" "$branch")
  default_session=$(_w_session_name "$repo" "$branch" "")

  echo "This will remove worktree AND delete branch '$branch'."
  if [ "$session_name" != "$default_session" ]; then
    echo "It also kills the tmux session '$session_name', which the profile's session setting shares between every branch it matches (windows open on other worktrees close too)."
  fi
  printf 'Type the name to confirm: '
  confirm=''
  read -r confirm
  if [ "$confirm" != "$branch" ]; then
    echo "Aborted — name didn't match."
    return 1
  fi

  tmux kill-session -t "=$session_name" 2>/dev/null

  # Leave the worktree first if we are in it (or below it).
  case "$(pwd -P)" in
    "$dest"|"$dest"/*) _w_chdir "$repo" || return 1 ;;
  esac

  echo "🗑️  Removing worktree: $branch"
  git -C "$repo" worktree remove "$dest" || return 1
  git -C "$repo" branch -D "$branch"
  echo "  ✅ Done"
)

_w_cd() (
  repo="$1" branch="$2"

  case "$branch" in
    --help|-h)
      echo "Usage: w cd <branch>"
      echo "Change directory into an existing worktree. Only a branch name is accepted,"
      echo "not a directory name."
      return 0 ;;
  esac

  [ -z "$branch" ] && { echo "usage: w cd <branch>"; return 1; }

  # The worktree git has the branch checked out in, wherever it is.
  dest='' rc=0
  dest=$(_w_switch_target "$repo" "$branch") || rc=$?
  case $rc in
    0|2) _w_chdir "$dest" ;;
    1) echo "No worktree has branch '$branch' checked out (see: worktree ls)"
       return 1 ;;
    *) return 1 ;;
  esac
)

_w_ls() (
  repo="${1:-}" flag="${2:-}"

  case "$flag" in
    --help|-h)
      echo "Usage: worktree ls [--all]"
      echo "List worktrees. Use --all for all repos."
      echo "The current worktree is marked with ▶."
      return 0 ;;
  esac

  if [ "$flag" = "--all" ] || [ -z "$repo" ]; then
    _w_collect_all_worktrees | _w_ls_format
    return
  fi

  git -C "$repo" worktree list | _w_ls_format
)

# Format `git worktree list` output grouped by repo, with a blank line
# between each repo and a ▶ marker on the current worktree.
_w_ls_format() (
  current="$PWD"
  awk -v current="$current" '
  BEGIN { n = 0 }
  {
    path = $1
    # Extract branch from [brackets]
    branch = ""
    idx = index($0, "[")
    if (idx > 0) {
      rest = substr($0, idx + 1)
      end = index(rest, "]")
      if (end > 0) branch = substr(rest, 1, end - 1)
    }
    if (branch == "") {
      split(path, p, "/"); branch = p[length(p)]
    }

    # Derive repo key
    split(path, parts, "/")
    np = length(parts)
    key = ""
    for (i = np; i >= 1; i--) {
      if (parts[i] ~ /-worktrees$/) {
        key = parts[i]
        sub(/-worktrees$/, "", key)
        break
      }
    }
    if (key == "") key = parts[np]

    # Store in order
    if (!(key in seen)) {
      seen[key] = 1
      order[++n] = key
    }
    groups[key] = groups[key] path "\t" branch "\n"
  }
  END {
    dim   = "\033[2m"
    reset = "\033[0m"
    for (gi = 1; gi <= n; gi++) {
      k = order[gi]
      if (gi > 1) printf "\n"
      printf "%s%s%s\n", dim, k, reset
      split(groups[k], entries, "\n")
      for (ei = 1; ei <= length(entries); ei++) {
        if (entries[ei] == "") continue
        split(entries[ei], f, "\t")
        wpath = f[1]; b = f[2]
        marker = (wpath == current) ? "  \342\226\266" : "   "
        printf "%s %-30s\n", marker, b
      }
    }
  }
  '
)

# ── Worktree discovery ─────────────────────────────────────────────

_w_collect_all_worktrees() (
  W_MAIN_REPO='' W_WORKTREES_DIR=''
  search_dirs=""

  if _w_repo_info 2>/dev/null; then
    search_dirs="$(dirname "$W_MAIN_REPO")"
  fi
  [ -d "$HOME/dev" ] && search_dirs="$search_dirs $HOME/dev"

  seen="" dir='' candidate=''
  for dir in $search_dirs; do
    for candidate in "$dir"/*/; do
      candidate="${candidate%/}"
      [ -d "$candidate/.git" ] || [ -f "$candidate/HEAD" ] || continue
      case " $seen " in
        *" $candidate "*) continue ;;
      esac
      seen="$seen $candidate"
      git -C "$candidate" worktree list 2>/dev/null
    done
  done | sort -u
)

# ── fzf integration ────────────────────────────────────────────────

_w_format_worktrees() (
  awk '{
    path = $1
    branch = ""
    idx = index($0, "[")
    if (idx > 0) {
      rest = substr($0, idx + 1)
      end = index(rest, "]")
      if (end > 0) branch = substr(rest, 1, end - 1)
    }
    n = split(path, parts, "/")
    repo_name = ""
    for (i = n; i >= 1; i--) {
      p = parts[i]
      if (p ~ /-worktrees$/) {
        repo_name = p
        sub(/-worktrees$/, "", repo_name)
        wt_branch = ""
        for (j = i + 1; j <= n; j++) {
          if (wt_branch != "") wt_branch = wt_branch "/"
          wt_branch = wt_branch parts[j]
        }
        if (wt_branch != "") branch = wt_branch
        break
      }
    }
    if (repo_name == "") {
      repo_name = parts[n]
      if (branch == "") branch = parts[n]
    }
    dim = "\033[2m"; reset = "\033[0m"
    printf "%s\t%s%s \342\200\272%s %s\n", path, dim, repo_name, reset, branch
  }'
)

_w_fzf_pick() {
  if ! command -v fzf >/dev/null 2>&1; then
    echo "fzf not installed — use 'w ls' and 'w cd <branch>'"
    return 1
  fi

  listing=''
  listing=$(cat)
  [ -z "$listing" ] && { echo "No worktrees found"; return 1; }

  formatted='' sel=''
  formatted=$(printf '%s\n' "$listing" | _w_format_worktrees)

  sel=$(printf '%s\n' "$formatted" | \
    fzf --height=40% --reverse --ansi \
        --delimiter='	' --with-nth=2 \
        --preview='git -C {1} log --oneline -5 2>/dev/null' \
        --preview-window=right:50%)

  [ -z "$sel" ] && return
  _w_chdir "${sel%%	*}"
}

_w_fzf() (
  repo="$1"
  git -C "$repo" worktree list | _w_fzf_pick
)

_w_fzf_all() (
  _w_collect_all_worktrees | _w_fzf_pick
)

_w_help() (
  bold="\033[1m" cyan="\033[36m" yellow="\033[33m" dim="\033[2m" reset="\033[0m"
  printf "${bold}WORKTREE${reset}(1)                    Git Worktree Helper                   ${bold}WORKTREE${reset}(1)\n\n"
  printf "${bold}NAME${reset}\n"
  printf "       worktree — git worktree helper (aliases: w, wt)\n\n"
  printf "${bold}SYNOPSIS${reset}\n"
  printf "       ${cyan}worktree${reset} [command] [options]\n\n"
  printf "${bold}COMMANDS${reset}\n"
  printf "       ${cyan}worktree${reset}                    interactive worktree switcher ${dim}(requires fzf)${reset}\n"
  printf "       ${cyan}worktree${reset} ${yellow}--all${reset}              interactive switcher across all repos\n"
  printf "       ${cyan}worktree${reset} ${yellow}clone${reset} <url> [br]   clone a repo headless for worktree workflows\n"
  printf "       ${cyan}worktree${reset} ${yellow}add${reset} <branch>       create a new worktree and cd into it\n"
  printf "       ${cyan}worktree${reset} ${yellow}<branch>${reset}            cd into worktree if it exists, otherwise create it\n"
  printf "       ${cyan}worktree${reset} ${yellow}<pr-url>${reset}            resolve a GitHub PR URL to its branch, then add/cd\n"
  printf "       ${cyan}worktree${reset} ${yellow}<tree-url>${reset}          resolve a GitHub branch tree URL, then add/cd\n"
  printf "       ${cyan}worktree${reset} ${yellow}rm${reset}  [<branch>]     remove a worktree ${dim}(prompts to delete branch)${reset}\n"
  printf "       ${cyan}worktree${reset} ${yellow}ls${reset} [--all]         list worktrees ${dim}(--all for all repos)${reset}\n"
  printf "       ${cyan}worktree${reset} ${yellow}cd${reset}  <branch>       cd into an existing worktree\n"
  printf "       ${cyan}worktree${reset} ${yellow}sync${reset}               fetch + fast-forward the default-branch worktree\n"
  printf "       ${cyan}worktree${reset} ${yellow}dev${reset} [<branch>]     launch tmux dev session from .worktree.toml\n"
  printf "       ${cyan}worktree${reset} ${yellow}help${reset}               show this help\n\n"
  printf "${bold}ALIASES${reset}\n"
  printf "       ${bold}w${reset} and ${bold}wt${reset} are set up by default. To disable:\n"
  printf "       ${dim}WORKTREE_NO_ALIASES=1${reset} before sourcing, or ${dim}unalias w wt${reset} afterwards.\n\n"
  printf "${bold}WORKTREE LAYOUT${reset}\n"
  printf "       Worktrees are created at ${dim}../<repo>-worktrees/<branch>${reset} relative to the\n"
  printf "       main repository. This works from any git repo or existing worktree.\n\n"
  printf "${bold}CONFIG${reset}\n"
  printf "       Place a ${bold}.worktree.toml${reset} in your repo root to define setup commands\n"
  printf "       and tmux dev sessions per branch pattern.\n"
  printf "       Its setup, pre and window commands run only with ${yellow}WORKTREE_ALLOW_REPO_COMMANDS=1${reset}\n"
  printf "       ${dim}(a committed config is code from the repo: review it first)${reset}.\n"
  printf "       Run ${cyan}worktree${reset} ${yellow}dev --help${reset} for the full config format and examples.\n\n"
  printf "${bold}DEPENDENCY BOOTSTRAP${reset}\n"
  printf "       On ${cyan}add${reset}, gitignored dependency dirs (${dim}node_modules, vendor${reset}) are cloned\n"
  printf "       from the main repo into the new worktree via copy-on-write, so it is\n"
  printf "       buildable immediately. If the branch changes deps, a follow-up install\n"
  printf "       (e.g. ${dim}npm install${reset}) only fetches the delta.\n"
  printf "       Declare deps with a ${bold}dep_dirs${reset} key in .worktree.toml: a top-level value\n"
  printf "       replaces the built-in defaults, and each ${dim}[profile]${reset} extends the base.\n"
  printf "       ${yellow}WORKTREE_DEP_DIRS${reset}=\"a b c\"     replace the whole set ${dim}(venv is not relocatable)${reset}\n"
  printf "       ${yellow}WORKTREE_NO_DEP_BOOTSTRAP=1${reset}   disable\n\n"
  printf "${dim}Run any subcommand with --help for more detail, e.g. worktree add --help${reset}\n"
)
