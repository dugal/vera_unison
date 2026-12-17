#!/usr/bin/env bash
#
# common.sh
#
# Shared code for VeraCrypt management scripts
#

# Function to source a sibling library, resolved relative to this script.
source_library() {
    local libname="$1"
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local libpath="$script_dir/../lib/$libname"

    if [[ -f "$libpath" ]]; then
        source "$libpath"
    else
        echo "Error: Library '$libname' not found at $libpath" >&2
        return 1
    fi
}

# Echo $1 as a single POSIX shell word, safe to embed in a command string that
# another shell will parse -- notably the peer's login shell, which is what ssh
# hands the joined command line to.
#
# The transform is the POSIX one: wrap in single quotes, and close/escape/reopen
# around each embedded single quote (' -> '\''). Inside single quotes a POSIX
# shell treats every other byte literally, including $ ` " \ * ? newline and
# tab, so nothing in the quoted word can be reinterpreted.
#
# Deliberately NOT `printf %q`: %q emits bash-specific $'...' ANSI-C quoting for
# control bytes, which assumes the consuming shell is bash. Single-quote
# literalness is the one behavior every POSIX shell agrees on, and it is already
# what every other remote command in this file relies on.
#
# Callers: check_vc_symlink_remote, vera_diag.sh list_archives_remote.
shell_quote() {
  local s="$1"
  local esc="'\\''"
  printf "'%s'" "${s//\'/$esc}"
}

# Functions for optional sudo execution with debug
#
# Takes the command as an argv list ("$@"), not as a string that a
# shell re-parses. Callers pass each argument separately and do NOT pre-quote
# paths; a container name or path containing a backtick, $(...), ${...}, a
# quote, or a space reaches the command as one literal argument. The sudo
# branch runs `sudo "$@"` rather than `sudo bash -c "$cmd"`, so nothing in a
# path is interpreted by a root shell.
run_cmd_with_optional_sudo() {
  local use_sudo="$1"
  shift

  # Print debug if needed. Rendered with %q rather than joined, so argument
  # boundaries stay visible and the line is unambiguous. No password passes
  # through argv -- veracrypt reads it from stdin via --stdin.
  if [ "${DEBUG_LEVEL:-0}" -gt 0 ]; then
    echo "[DEBUG] Would run: $(printf '%q ' "$@")"
  fi

  # If debug level < 2, we actually run the command
  if [ "${DEBUG_LEVEL:-0}" -lt 2 ]; then
    if [ "$use_sudo" = true ]; then
      echo "This script requires administrative privileges. Continuing with sudo..."
      sudo "$@"
    else
      "$@"
    fi
  else
    # Debug level 2 => skip
    if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
      echo "[DEBUG] Skipping execution (debug level 2)."
    fi
  fi
}

# The debug modes are long-only. --debug prints each command and runs
# it (DEBUG_LEVEL=1); --dry-run prints each command and skips it
# (DEBUG_LEVEL=2). Giving both is an error. $1 is the option as typed
# (`--debug`, `--dry-run`, or either with `=value`, which is refused).
set_debug_flag() {
  case "$1" in
    --debug=*|--dry-run=*)
      error_msg "${1%%=*} takes no value."
      exit 1 ;;
  esac
  if [ -n "${DEBUG_FLAG_GIVEN:-}" ] && [ "$DEBUG_FLAG_GIVEN" != "$1" ]; then
    error_msg "--debug and --dry-run cannot be combined: --debug runs each command, --dry-run skips it."
    exit 1
  fi
  DEBUG_FLAG_GIVEN="$1"
  case "$1" in
    --debug)   DEBUG_LEVEL=1 ;;
    --dry-run) DEBUG_LEVEL=2 ;;
  esac
}

# -D and -E were removed in v3.0.0; refuse them naming the
# replacement rather than reporting an unknown option. $1 is D or E.
refuse_removed_debug_flag() {
  case "$1" in
    D) error_msg "-D was removed in v3.0.0: use --debug." ;;
    E) error_msg "-E was removed in v3.0.0: use --dry-run." ;;
  esac
  exit 1
}

# resolve a non-interactive password source for create/mount, printed
# on stdout (captured by the caller into a variable -- never echoed to the
# terminal, never placed on a command line). Precedence:
#   1. --stdin  => read exactly one line from THIS process's stdin.
#   2. $VERA_PASSWORD (env fallback).
# When neither is active, prints nothing and the caller leaves veracrypt to
# prompt interactively (the default, unchanged behavior). The password is
# forwarded to veracrypt via its `--stdin` flag, so it stays out of `ps` and
# out of the `--debug`/`--dry-run` echo (which prints the command string only).
read_noninteractive_password() {
  local use_stdin="$1"
  local _pw=""
  if [ "$use_stdin" = true ]; then
    IFS= read -r _pw || true
    printf '%s' "$_pw"
  elif [ -n "${VERA_PASSWORD:-}" ]; then
    printf '%s' "$VERA_PASSWORD"
  fi
}

# info_msg => only print if QUIET_MODE=false
info_msg() {
  if [ "${QUIET_MODE:-false}" = false ]; then
    echo "$@"
  fi
}

warn_msg() {
  >&2 echo "WARNING: $@"
}

error_msg() {
  >&2 echo "ERROR: $@"
}

# baseline ignore policy lives in the managed unison profile
# (vera-sync.prf), seeded once, rather than as -ignore CLI flags. Users edit
# their own profile in place and vera-sync preserves any non-empty content
# byte-for-byte (the extension point). Defined here so the list lives
# in one place and survives the scripts/inline-lib distribution step.
#
# The baseline is split into two emitters, each wrapped in a named guard
# section by write_baseline_profile. `vera diag profile` reads the
# emitters to decide what a profile is missing, so the list has exactly one
# definition -- do not restate baseline content in the reporter, the README,
# or a test.

# Marker text for the guarded sections. Chosen when the baseline was first fenced so
# the follow-on that reconciles these regions is purely additive: every
# profile this project has ever seeded already carries the delimiters.
# Requirements it has to keep meeting -- unique, greppable
# (`grep 'vera-sync managed section'`), stable across versions (so: no
# version string in the marker), and distinguishable per named section,
# because a future reconciler propagates each section independently.
#
# Inert here: write_baseline_profile seeds once and never rewrites, so
# nothing in this project reads the markers back yet. unison accepts
# full-line `#` comments, and profile content is not an input to the archive
# hash, so they cost two lines per section and nothing else.
vera_section_begin() {
  echo "# BEGIN vera-sync managed section: $1"
}

vera_section_end() {
  echo "# END vera-sync managed section: $1"
}

# Scalar preferences in the baseline.
#
# `log = false`: unison's `log` defaults to true and appends
# full-path actions to `unison.log` in the unison directory -- a plaintext
# description of encrypted content, outliving the mount. Measured at 22 MB /
# 62,811 lines on the reference deployment. Disabling fails closed; pointing
# `logfile` at encrypted storage instead fails open, because unison writes
# into an unmounted mount point without erroring.
#
# Emitted BEFORE the ignores, and the position is deliberate: unison resolves
# scalar preferences last-assignment-wins, so anything the operator writes
# further down the file overrides what this section asserts. That preserves
# the user extension point -- a user who wants logging back adds
# `log = true` below and it takes effect. A future reconciler inherits this ordering as
# policy, not as an accident of layout.
baseline_prefs() {
  cat <<'PREFS'
log = false
PREFS
}

# Ignore directives in the baseline.
#
# These accumulate and are order-independent (measured against unison
# 2.54.0), so position within the section carries no meaning -- new entries
# are appended.
#
# `.worktrees`: git worktrees are per-machine throwaway state and
# must never sync between sides.
#
# Later additions. The governing principle is that a baseline entry is a
# global assertion, so it belongs here only if it is correct for every peer,
# every role, and every topology:
#   .venv*       -- a virtualenv hardcodes absolute paths, symlinks a
#                   specific interpreter build, and carries arch-specific
#                   compiled extensions; syncing one yields a venv that
#                   fails on the far side while appearing intact. The glob
#                   covers .venv, .venv-dev, .venv-base. `*` does not match
#                   a leading `.` at the start of a name, which is why the
#                   literal dot is written out.
#   node_modules -- same argument.
#   __pycache__  -- same argument. Complementary to *.pyc rather than
#   *.pyc           redundant with it: __pycache__ alone still propagates a
#                   loose legacy-layout .pyc beside its source, and *.pyc
#                   alone still propagates an empty __pycache__ directory.
#                   Both measured; ship both.
#   .git         -- added as a FLOOR, reversing the original decision.
#                   Syncing .git through unison is not context-dependent but
#                   unconditionally wrong: the object store merges silently
#                   and bidirectionally while refs, index and reflogs
#                   conflict and never converge, leaving each side with the
#                   other's commit dangling and `git fsck` exiting 0.
#                   `Name` is the matcher because it catches .git at any
#                   depth and also a submodule's .git FILE; BelowPath cannot
#                   express any-depth and Regex buys nothing.
#
#                   Two limits, both documented in the README because a
#                   partial protection that reads as a complete one is worse
#                   than none: it prevents object-store corruption but NOT
#                   the working-tree hazard of syncing a repo used on two
#                   machines, and it does not cover bare repositories, which
#                   have no .git component to match.
baseline_ignores() {
  cat <<'IGNORES'
ignore = Name .DS_Store
ignore = Name ._*
ignore = Name Thumbs.db
ignore = Name __MACOSX
ignore = Name .bash_history
ignore = Name .keychain
ignore = Name .unison
ignore = Name unison.log
ignore = Name .svn
ignore = Name .worktrees
ignore = Name .venv*
ignore = Name node_modules
ignore = Name __pycache__
ignore = Name *.pyc
ignore = Name .git
IGNORES
}

write_baseline_profile() {
  local profile_file="$1"
  {
    cat <<'PREAMBLE'
# vera-sync managed profile (seeded once on first run; not modified afterward).
# You may add, remove, or change unison directives below; vera-sync will
# preserve any non-empty contents byte-for-byte.
#
# The BEGIN/END markers delimit what vera-sync considers its own baseline.
# Nothing rewrites them today; `vera diag profile` reads the baseline to
# report what a profile is missing, and never writes.
PREAMBLE
    echo
    vera_section_begin "baseline-prefs"
    baseline_prefs
    vera_section_end "baseline-prefs"
    echo
    vera_section_begin "baseline-ignores"
    baseline_ignores
    vera_section_end "baseline-ignores"
  } > "$profile_file"
}

# Archive-hash preflight helpers.
#
# Unison's archive name depends on local/remote root strings, profile name,
# and unison version. These helpers feed the preflights that gate sync_volumes
# against the failure modes from prior canonicalization spikes:
#   - version mismatch between sides (archive format marker drift)
#   - SSD ordinal drift (different on-disk inode -> different canonical path)
#   - missing VC symlink (would force unison onto the unstable mount path)

# Echo the local unison version (X.Y.Z), empty if unison is unavailable.
local_unison_version() {
  unison -version 2>/dev/null | head -1 \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# Echo the remote unison version (X.Y.Z) via SSH. Empty on SSH failure or
# missing unison; callers must distinguish from a successful empty result.
remote_unison_version() {
  local host="$1"
  ssh -o BatchMode=yes "$host" 'unison -version 2>/dev/null' \
    | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# Echo the first sibling of /Volumes/<ssd_name> with an ordinal suffix
# ("<ssd_name> N" for some N), empty if no drift. Always returns 0.
# VERA_SYNC_VOLUMES_DIR overrides /Volumes (test-only).
detect_ssd_ordinal_drift() {
  local ssd_name="$1"
  local prefix="${VERA_SYNC_VOLUMES_DIR:-/Volumes}"
  ls -d "$prefix/${ssd_name} "[0-9]* 2>/dev/null | head -1
}

# 0 if $home/$name is a symlink, 1 otherwise.
check_vc_symlink_local() {
  local home="$1"
  local name="$2"
  [ -L "$home/$name" ]
}

# 0 if the remote $HOME/$name is a symlink, 1 otherwise (or on SSH failure).
#
# $name must go through shell_quote. ssh has no argv-passing mode --
# everything after the host is joined into one string that the peer's login
# shell parses -- so an unquoted name containing $(...) or a backtick executed
# on the PEER. Confirmed exploitable against a live host on 2026-09-12.
check_vc_symlink_remote() {
  local host="$1"
  local name="$2"
  ssh -o BatchMode=yes "$host" "test -L \"\$HOME/\"$(shell_quote "$name")"
}

# Echo the canonical local home via the OS user record. macOS dscl source
# (`dscl . -read /Users/<user> NFSHomeDirectory`), not $HOME, so that mount-
# aliased entry paths (/Users/<login>/...) resolve to the canonical record
# (/Users/<canonical>/...). Uses `id -un` to be correct under sudo -i.
# Empty on failure -- callers should treat that as fatal.
canonical_home_local() {
  dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null \
    | sed -n 's/^NFSHomeDirectory: //p'
}

# Echo the canonical ssh:// URL base (no trailing slash, no path) for a
# user-supplied host string. Format: ssh://<user>@<hostname>:<port>
# Derived from `ssh -G <input>` so DNS names, SSH config Host aliases,
# and IPs collapse to a single stable form. Empty on
# failure -- callers should treat that as fatal.
canonical_ssh_url() {
  local input="$1"
  ssh -G "$input" 2>/dev/null | awk '
    /^hostname / { h = $2 }
    /^user / { u = $2 }
    /^port / { p = $2 }
    END {
      if (h == "" || u == "") exit 1
      if (p == "") p = "22"
      printf "ssh://%s@%s:%s", u, h, p
    }
  '
}

# Sync records (Rule 7, relocated into encrypted storage in v3.0.0).
#
# After each successful sync the initiator records the canonical inputs and
# the observed archive hash(es), one file per sync target, beside the unison
# state that side used:
#
#   <unison_dir>/vera-last-sync/<name>.<key>
#
# where <unison_dir> is the container's state directory, or the state vault's
# for a plain (-d) name, and <key> is sync_record_key of the far side's
# canonical spec. A side still on the plaintext default unison directory gets
# no record: nothing vera writes about a container sits outside encryption.
# The record is diagnostic-only (spec.md "Cached canonical tuple", decision
# 2026-12-03): it drives canonicalization-diff messages and `vera diag sync`,
# and nothing gates on it. Only the initiator writes one.
#
# archive_hash values come from `ls -t <unison_dir>/ar*` after the successful
# sync (via find_unison_dir per side), not from reimplementing unison's hash.
SYNC_RECORD_SUBDIR="vera-last-sync"

# The pre-v3.0.0 record, one per container name in plaintext $HOME. Nothing
# writes it any more; `vera clean` removes ~/.vera-sync as dead residue.
vera_sync_cache_file() {
  local dir_name="$1"
  echo "$HOME/.vera-sync/last-sync.$dir_name"
}

# Filesystem-safe key for a far side's canonical spec: the first 16 hex of
# its sha256. The readable spec is in the record's content.
sync_record_key() {
  printf '%s' "$1" | shasum -a 256 | cut -c1-16
}

# Path of the record for <name> synced against <remote_spec>, under
# <unison_dir>.
sync_record_file() {
  local unison_dir="$1" name="$2" remote_spec="$3"
  echo "$unison_dir/$SYNC_RECORD_SUBDIR/$name.$(sync_record_key "$remote_spec")"
}

# Every record for <name> under <unison_dir>, one path per line. A name may
# contain dots, so match on the fixed-width key rather than the first dot.
sync_record_files() {
  local unison_dir="$1" name="$2" f
  for f in "$unison_dir/$SYNC_RECORD_SUBDIR/$name".*; do
    [ -f "$f" ] || continue
    [[ "${f#"$unison_dir/$SYNC_RECORD_SUBDIR/$name."}" =~ ^[0-9a-f]{16}$ ]] || continue
    printf '%s\n' "$f"
  done
}

# Every name with a record under <unison_dir>, one per line.
sync_record_names() {
  local unison_dir="$1" f b
  for f in "$unison_dir/$SYNC_RECORD_SUBDIR"/*; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    [[ "$b" =~ ^(.+)\.[0-9a-f]{16}$ ]] || continue
    printf '%s\n' "${BASH_REMATCH[1]}"
  done
}

# Read a single field from a record file. Empty on missing field/file.
get_record_field() {
  local file="$1" field="$2"
  [ -f "$file" ] || return 0
  awk -F= -v key="$field" '$1 == key { sub(/^[^=]+=/, ""); print; exit }' "$file"
}

# Write a record. local_hash/remote_hash may be empty (an SSD pair has no
# separate remote). Never creates <unison_dir> itself: it is the state
# directory `vera mount` made, and a missing one means the container went
# away mid-run.
write_sync_record() {
  local unison_dir="$1" dir_name="$2" canonical_local="$3" canonical_remote="$4"
  local unison_ver="$5" local_hash="$6" remote_hash="$7"
  [ -d "$unison_dir" ] || return 1
  mkdir -p "$unison_dir/$SYNC_RECORD_SUBDIR" 2>/dev/null || return 1
  {
    echo "canonical_local_root=$canonical_local"
    echo "canonical_remote_spec=$canonical_remote"
    echo "profile_name=vera-sync"
    echo "unison_version=$unison_ver"
    echo "local_archive_hash=$local_hash"
    echo "remote_archive_hash=$remote_hash"
    echo "last_success_timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$(sync_record_file "$unison_dir" "$dir_name" "$canonical_remote")"
}

# Echo each canonicalization change since the pair's last sync as a one-line
# info message. No-op when <record> does not exist. The record is per target,
# so the far side never differs; the local root and unison version can.
emit_canonicalization_diff() {
  local record="$1" dir_name="$2" new_local="$3" new_uver="$4"
  [ -f "$record" ] || return 0
  local last_ts old_local old_uver
  last_ts=$(get_record_field "$record" "last_success_timestamp")
  old_local=$(get_record_field "$record" "canonical_local_root")
  old_uver=$(get_record_field "$record" "unison_version")
  if [ "$old_local" != "$new_local" ]; then
    info_msg "Canonicalized local '$dir_name': $old_local -> $new_local (changed since last sync $last_ts)"
  fi
  if [ -n "$old_uver" ] && [ "$old_uver" != "$new_uver" ]; then
    info_msg "Canonicalized unison version '$dir_name': $old_uver -> $new_uver (changed since last sync $last_ts)"
  fi
}

# Resolve unison's archive-dir per side, mirroring unison's own resolution
# Priority:
#   1. $UNISON set in the relevant shell.
#   2. ~/.unison/ already exists as a directory.
#   3. macOS (uname Darwin): ~/Library/Application Support/Unison.
#   4. Otherwise: ~/.unison.
# Usage:
#   find_unison_dir            -- local resolution
#   find_unison_dir --create   -- local, mkdir -p the resolved path
#   find_unison_dir <host>     -- remote resolution via ssh (host may carry
#                                 user@ / port; same probe vera-sync uses)
#   find_unison_dir --create <host>  -- remote with mkdir -p
#   find_unison_dir --unison-dir <path>        -- local, dictated: no cascade
#   find_unison_dir --unison-expr <expr> <host>  -- remote, dictated
# Output: single path on stdout. Empty on ssh failure for the remote form.
#
# When relocation is in effect the caller has already
# computed the state directory, so it is DICTATED here rather than probed.
# This matters beyond tidiness. The dictated path is carried to the responder
# by `-servercmd 'env UNISON=<path> unison'`, which is invisible to a probe
# asking the peer what $UNISON is in its own non-interactive shell -- where it
# is always unset (measured 2026-08-16). Leaving the probes in place would
# have them report ~/.unison while unison's server process wrote inside the
# container: footgun 2 reintroduced by the mechanism chosen to fix it, with
# `vera diag sync` naming the wrong directory and capture_remote_archive_hash
# returning a stale or empty hash (a known empty-hash bug class). Every channel is
# driven from one computed value instead.
find_unison_dir() {
  local create=false host="" dictated="" dictated_expr=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --create) create=true; shift ;;
      --unison-dir) dictated="$2"; shift 2 ;;
      --unison-expr) dictated_expr="$2"; shift 2 ;;
      *) host="$1"; shift ;;
    esac
  done

  # Dictated, remote: the expression carries its own quoting discipline
  # (remote_state_dir_expr -- $HOME for the responder's shell, the remainder
  # inert), so it is interpolated, not shell_quoted again here. Printed back
  # resolved so callers and `vera diag sync` display the peer's real path.
  if [ -n "$dictated_expr" ] && [ -n "$host" ]; then
    local create_stmt=""
    [ "$create" = true ] && create_stmt='mkdir -p "$path";'
    ssh -o BatchMode=yes "$host" "
      path=$dictated_expr
      $create_stmt
      printf '%s\n' \"\$path\"
    "
    return
  fi

  # Dictated, local.
  if [ -n "$dictated" ]; then
    [ "$create" = true ] && mkdir -p "$dictated"
    printf '%s\n' "$dictated"
    return
  fi

  if [ -n "$host" ]; then
    # Audit: $create_stmt is interpolated into the remote command
    # string, but it is one of exactly two internal literals -- empty, or
    # `mkdir -p "$path";` -- and never carries user or peer data. No
    # shell_quote needed; keep it that way if this branch is ever extended.
    local create_stmt=""
    [ "$create" = true ] && create_stmt='mkdir -p "$path";'
    ssh -o BatchMode=yes "$host" "
      if [ -n \"\${UNISON:-}\" ]; then
        path=\"\$UNISON\"
      elif [ -d \"\$HOME/.unison\" ]; then
        path=\"\$HOME/.unison\"
      elif [ \"\$(uname)\" = Darwin ]; then
        path=\"\$HOME/Library/Application Support/Unison\"
      else
        path=\"\$HOME/.unison\"
      fi
      $create_stmt
      printf '%s\n' \"\$path\"
    "
    return
  fi

  local path
  if [ -n "${UNISON:-}" ]; then
    path="$UNISON"
  elif [ -d "$HOME/.unison" ]; then
    path="$HOME/.unison"
  elif [ "$(uname)" = "Darwin" ]; then
    path="$HOME/Library/Application Support/Unison"
  else
    path="$HOME/.unison"
  fi
  [ "$create" = true ] && mkdir -p "$path"
  printf '%s\n' "$path"
}

# ---------------------------------------------------------------------------
# Residue outside the unison directory in use
# ---------------------------------------------------------------------------

# The macOS fallback of find_unison_dir's cascade, for this node. Empty on
# other platforms. Kept beside find_unison_dir so the two literals change
# together.
unison_library_dir() {
  [ "$(uname)" = "Darwin" ] || return 0
  printf '%s\n' "$HOME/Library/Application Support/Unison"
}

# Print the unison directories this node can read without dictation, one
# per line, resolved, deduplicated: find_unison_dir as this shell sees it,
# and the cascade without $UNISON -- what a responder's non-interactive ssh
# shell and an un-dictated `vera sync` read. Only directories that exist.
unison_dirs_in_use() {
  local d r seen=""
  for d in "$(find_unison_dir)" "$(unset UNISON; find_unison_dir)"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    r=$(cd -P "$d" && pwd -P) || continue
    case "$seen" in *"|$r|"*) continue ;; esac
    seen="$seen|$r|"
    printf '%s\n' "$r"
  done
}

# Print the dormant unison directory, if any: the macOS Library fallback
# while $HOME/.unison exists. find_unison_dir's cascade never reaches it
# then, for this shell or for a responder over ssh, so nothing reads it
# again. Not the mirror case ($HOME/.unison while $UNISON points elsewhere):
# a responder's ssh shell has no $UNISON and still reads $HOME/.unison, so
# that directory is never treated as dormant.
dormant_unison_dir() {
  local lib r u
  lib=$(unison_library_dir)
  [ -n "$lib" ] && [ -d "$lib" ] && [ -d "$HOME/.unison" ] || return 0
  r=$(cd -P "$lib" && pwd -P) || return 0
  while IFS= read -r u; do
    [ "$u" = "$r" ] && return 0   # $UNISON points at it: in use
  done < <(unison_dirs_in_use)
  printf '%s\n' "$r"
}

# Print stray unison logs: unison.log* in $HOME and in every unison
# directory in use. Logs inside the dormant directory are not listed; that
# directory is reported (and removed) whole.
stray_unison_logs() {
  local d f
  { printf '%s\n' "$HOME"; unison_dirs_in_use; } | while IFS= read -r d; do
    for f in "$d"/unison.log*; do
      [ -f "$f" ] && printf '%s\n' "$f"
    done
  done
}

# ---------------------------------------------------------------------------
# Stray unison state -- `.unison` dirs and logs nothing reads
# ---------------------------------------------------------------------------

# Paths below $HOME the stray-state walk never enters, resolved, one per
# line. $HOME/Library: CloudStorage mounts there hang a walk, and the
# Library unison dir is already the dormant class. $HOME/.Trash: whatever is
# there is already on its way out. A function, not a literal, so one place
# names the pruned set.
stray_prune_paths() {
  local home="$1"
  printf '%s\n' "$home/Library" "$home/.Trash"
}

# Print stray unison state under $HOME, one item per line as `<kind> <path>`
# (kind `dir` or `log`; the path is the rest of the line, resolved):
#   dir  -- a `.unison` directory other than the unison dirs in use and the
#           dormant dir. A deliberate non-vera setup ($UNISON pointing at one
#           of them in another shell) looks the same, so callers report these
#           and delete only on an explicit per-path request, never by default.
#   log  -- a unison.log* file outside $HOME's top level (those are
#           stray_unison_logs), outside the dirs in use and the dormant dir,
#           and outside every reported dir (a dir is reported whole).
# One `find -xdev` walk with no depth limit: never descends into a mount (a
# container's own state dir is on the container's device), never follows a
# symlink (find's default -P; `-type d` is false for a symlinked `.unison`).
stray_unison_state() {
  local home d r f skip p
  home=$(cd -P "$HOME" 2>/dev/null && pwd -P) || return 0

  local -a known=() prune=() dirs=() logs=() expr=()
  while IFS= read -r d; do [ -n "$d" ] && known+=("$d"); done \
    < <(unison_dirs_in_use; dormant_unison_dir)
  while IFS= read -r p; do [ -n "$p" ] && prune+=("$p"); done \
    < <(stray_prune_paths "$home")

  for p in "${prune[@]}"; do
    expr+=(-path "$p" -prune -o)
  done
  while IFS= read -r f; do
    case "$f" in
      */.unison) dirs+=("$f") ;;
      *) logs+=("$f") ;;
    esac
  done < <(find "$home" -xdev "${expr[@]}" \
             \( -type d -name .unison -print \) -o \
             \( -type f -name 'unison.log*' -print \) 2>/dev/null)

  local -a stray=()
  for d in ${dirs[@]+"${dirs[@]}"}; do
    r=$(cd -P "$d" 2>/dev/null && pwd -P) || continue
    skip=false
    for p in ${known[@]+"${known[@]}"}; do
      [ "$r" = "$p" ] && { skip=true; break; }
    done
    [ "$skip" = true ] && continue
    stray+=("$r")
    printf 'dir %s\n' "$r"
  done

  for f in ${logs[@]+"${logs[@]}"}; do
    [ "$(dirname "$f")" = "$home" ] && continue
    skip=false
    for p in ${known[@]+"${known[@]}"} ${stray[@]+"${stray[@]}"}; do
      case "$f" in "$p"/*) skip=true; break ;; esac
    done
    [ "$skip" = true ] && continue
    printf 'log %s\n' "$f"
  done
}

# True for a unison state file name: ar/fp/sc/lk followed by a hex name of
# any length (32-hex today, 8-hex in pre-2.x layouts).
is_unison_state_name() {
  [[ "$1" =~ ^(ar|fp|sc|lk)[0-9a-fA-F]+$ ]]
}

# Facts about one stray path, for a report: one `<key> <value>` line each.
#   entries <n>       entries below it, recursively (1 for a file)
#   size_kb <n>       du -sk
#   newest <date>     newest file mtime in it, or the file's (YYYY-MM-DD);
#                     `-` when it holds no files
#   state <n>         ar/fp/sc/lk files with hex names, recursively
#   unrecognized <n>  ar* state files whose header archive_header_roots
#                     cannot read
#   root <pair>       one line per distinct pair its archives name,
#                     `<own root> <-> //<host>/<path>`
# Archive roots come from headers only; never `unison -showarchive`, which
# runs a real sync.
stray_path_facts() {
  local path="$1" n newest=0 m f base hdr rh rp h1 p1 h2 p2 other
  local state=0 unrec=0 seen="" pair
  if [ -d "$path" ]; then
    n=$(find "$path" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')
  else
    n=1
  fi
  printf 'entries %s\n' "$n"
  printf 'size_kb %s\n' "$(du -sk "$path" 2>/dev/null | awk '{print $1}')"

  local -a roots=()
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    m=$(stat -f '%m' "$f" 2>/dev/null || stat -c '%Y' "$f" 2>/dev/null || echo 0)
    [ "$m" -gt "$newest" ] && newest=$m
    base=${f##*/}
    is_unison_state_name "$base" || continue
    state=$((state + 1))
    case "$base" in ar*) ;; *) continue ;; esac
    if ! hdr=$(archive_header_roots "$f"); then
      unrec=$((unrec + 1)); continue
    fi
    {
      IFS= read -r rh; IFS= read -r rp
      IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2
    } <<< "$hdr"
    if [ "$h1" = "$rh" ] && [ "$p1" = "$rp" ]; then
      other="//$h2/$p2"
    else
      other="//$h1/$p1"
    fi
    pair="$rp <-> $other"
    case "$seen" in *"|$pair|"*) continue ;; esac
    seen="$seen|$pair|"
    roots+=("$pair")
  done < <(find "$path" 2>/dev/null)

  if [ "$newest" -eq 0 ]; then
    printf 'newest -\n'   # no files below it: no date to report
  else
    printf 'newest %s\n' "$(date -r "$newest" '+%Y-%m-%d' 2>/dev/null || date -d "@$newest" '+%Y-%m-%d' 2>/dev/null)"
  fi
  printf 'state %s\n' "$state"
  printf 'unrecognized %s\n' "$unrec"
  for pair in ${roots[@]+"${roots[@]}"}; do
    printf 'root %s\n' "$pair"
  done
}

# stray_path_facts for a report: a one-line summary first -- for a dir
# `<n> entries, <n> KB, newest <date>, <n> unison state file(s)` (plus
# `, <n> unrecognized` when any), for a file `<n> KB, last written <date>`
# -- then the `root <pair>` lines unchanged.
# Shared by `vera clean` and `vera diag sync` so both say the same thing.
stray_path_summary() {
  local k v entries="" size="" newest="" state="" unrec=0
  local -a roots=()
  while IFS=' ' read -r k v; do
    case "$k" in
      entries) entries=$v ;;
      size_kb) size=$v ;;
      newest) newest=$v ;;
      state) state=$v ;;
      unrecognized) unrec=$v ;;
      root) roots+=("$v") ;;
    esac
  done < <(stray_path_facts "$1")
  local line
  if [ -d "$1" ]; then
    line="${entries:-?} entries, ${size:-?} KB, newest ${newest:-?}, ${state:-0} unison state file(s)"
    [ "$unrec" -gt 0 ] 2>/dev/null && line="$line, $unrec unrecognized"
  else
    line="${size:-?} KB, last written ${newest:-?}"
  fi
  printf '%s\n' "$line"
  for v in ${roots[@]+"${roots[@]}"}; do
    printf 'root %s\n' "$v"
  done
}

# Echo the local archive hash of the most recently touched ar* file in
# unison's archive-dir. Empty if none exists.
#
# Takes the resolved directory as an optional argument: under
# relocation the caller knows the per-container state directory and the
# default resolution would answer for the wrong one.
capture_local_archive_hash() {
  local unison_dir="${1:-}"
  [ -n "$unison_dir" ] || unison_dir=$(find_unison_dir)
  local newest
  newest=$(ls -t "$unison_dir"/ar* 2>/dev/null | head -1)
  [ -n "$newest" ] || return 0
  basename "$newest" | sed 's/^ar//'
}

# Echo the remote archive hash of the most recently touched ar* file in
# the remote's unison archive-dir. Empty if none exists or SSH fails.
#
# Second argument is the dictated remote state-dir EXPRESSION from
# remote_state_dir_expr: when given, the peer is told the path
# rather than asked for it. Without it the peer's own cascade applies, which
# is the correct answer for a container that has not been relocated.
capture_remote_archive_hash() {
  local host="$1"
  local dictated_expr="${2:-}"
  if [ -n "$dictated_expr" ]; then
    ssh -o BatchMode=yes "$host" "
      unison_dir=$dictated_expr
      newest=\$(ls -t \"\$unison_dir\"/ar* 2>/dev/null | head -1)
      [ -n \"\$newest\" ] || exit 0
      basename \"\$newest\" | sed \"s/^ar//\"
    "
    return
  fi
  ssh -o BatchMode=yes "$host" '
    if [ -n "${UNISON:-}" ]; then
      unison_dir="$UNISON"
    elif [ -d "$HOME/.unison" ]; then
      unison_dir="$HOME/.unison"
    elif [ "$(uname)" = "Darwin" ]; then
      unison_dir="$HOME/Library/Application Support/Unison"
    else
      unison_dir="$HOME/.unison"
    fi
    newest=$(ls -t "$unison_dir"/ar* 2>/dev/null | head -1)
    [ -n "$newest" ] || exit 0
    basename "$newest" | sed "s/^ar//"
  '
}

# ---------------------------------------------------------------------------
# Internal-sibling state placement
# ---------------------------------------------------------------------------
#
# unison's state -- the ar*/fp* archives, the default backup directory, and
# (under option B) the authoritative profile -- lives INSIDE each container
# and ABOVE the replica root:
#
#     <base>/mount/<name>/<name>     internal top-level dir == replica root
#     <base>/mount/<name>/.unison    state dir == $UNISON
#     <base>/<name> -> <base>/mount/<name>/<name>   existing mount symlink
#
# unison descends from the symlink path, never from <mount>/<name>, so it
# cannot traverse the state directory: containment is structural rather than
# an ignore or an exclusion, and `-F local|remote`'s `-ignorearchives -force`
# cannot reach a path above the replica root either.
#
# The path is reached as $HOME/<name>/../.unison through the mount symlink
# each node already maintains, so only the container NAME has to agree across
# a topology -- differing usernames, /Users vs /home, and a peer whose mount
# directory differs all fall out for free.
#
# Adoption is by PRESENCE rather than by a flag: see resolve_repo_state in
# sync_volumes.sh.

# The home-relative remainder of a container's state dir. Kept separate from
# the absolute form because the remote channels must send this part inert
# while leaving $HOME for the responder's own shell to expand.
container_state_rel() {
  printf '%s\n' "$1/../.unison"
}

# Absolute local path of a container's state dir. Second argument overrides
# $HOME (sync_volumes.sh passes the canonical home from the canonicalization preflight).
container_state_dir() {
  local name="$1" home="${2:-$HOME}"
  printf '%s\n' "$home/$(container_state_rel "$name")"
}

# A container's authoritative profile. Per container, seeded
# once, preserved byte-for-byte thereafter -- no stub, no include, nothing
# mount-dependent.
container_profile_path() {
  printf '%s\n' "$(container_state_dir "$1" "${2:-$HOME}")/vera-sync.prf"
}

# ---------------------------------------------------------------------------
# The per-node state vault
# ---------------------------------------------------------------------------
#
# A small container whose only job is to hold the unison state of every side
# that has no container of its own (pure `-d` pairs, the plain side of a
# hybrid pair). On disk it is an ordinary container; vera treats the NAME
# specially: mounted first, unmounted last, never a repo, never on an SSD.
#
# The name is fixed because the initiator dictates the peer's path by name,
# exactly as container names must agree across a topology. No dot: `vera
# mount` strips an extension with ${name%.*}.
#
# Its state directory is the ordinary container derivation for this name --
# $HOME/vera-state/../.unison, inside the vault, above its (empty) internal
# directory -- so every state-dir helper works on it unchanged and all plain
# sides share one unison dir.
VAULT_NAME="vera-state"

is_vault_name() {
  [ "$1" = "$VAULT_NAME" ]
}

# Options are read up to the first operand (POSIX getopts); anything after
# it used to be dropped without a word, so `vera unmount mySSD -c alpha`
# dismounted everything and ejected. Refuse instead, before anything happens.
# Call after the getopts shift with the operands, e.g.
#   refuse_late_options "the SSD name" 1 "$@"
# <max> is how many operands the subcommand takes (0: any number).
refuse_late_options() {
  local what="$1" max="$2" prog="${VERA_PROG:-$0}" a
  shift 2
  [ $# -gt 0 ] || return 0
  for a in "${@:2}"; do
    case "$a" in
      -?*)
        error_msg "'$a' comes after $what ('$1') and would not be read. Options go before it: $prog [options] $1"
        exit 1 ;;
    esac
  done
  if [ "$max" -gt 0 ] && [ $# -gt "$max" ]; then
    error_msg "unexpected argument(s) after $what ('$1'): ${*:$((max + 1))}"
    exit 1
  fi
}

# Container selection (-c <name> on mount, unmount and sync).
#
# 0 when <word> is one of the remaining arguments.
word_in() {
  local w="$1" x
  shift
  for x in "$@"; do
    [ "$x" = "$w" ] && return 0
  done
  return 1
}

# 0 when <volume_dir> holds a container file named <name>: the bare name or
# <name>.<ext> with a single extension, the same match vera mount uses.
container_file_exists() {
  local v="$1" n="$2" c e
  for c in "$v/$n" "$v/$n".*; do
    [ -f "$c" ] || continue
    e=${c#"$v/$n"}; e=${e#.}
    case "$e" in *.*) continue ;; esac
    return 0
  done
  return 1
}

# Refuse (exit 1) when any selected name has no container file in
# <volume_dir>, naming every one, before anything is mounted or dismounted.
# Args: <volume_dir> <name>...
require_selected_containers() {
  local v="$1" n missing=""
  shift
  for n in "$@"; do
    container_file_exists "$v" "$n" || missing="$missing $n"
  done
  if [ -n "$missing" ]; then
    error_msg "-c: no container named${missing} in '$v'. Nothing was done."
    exit 1
  fi
}

vault_state_dir() {
  container_state_dir "$VAULT_NAME" "${1:-$HOME}"
}

# This node's vault, as the D5 placement rule distinguishes it. Prints one
# word:
#   mounted   <home>/vera-state is the mount symlink into a mounted vault
#             (the strict symlink_into_mount test, so "in the vault" can
#             never mean a plaintext directory beside some other target)
#   dangling  <home>/vera-state exists as a symlink but is not that: the vault
#             exists and is not mounted (unmount leaves the symlink)
#   absent    no symlink: this node has never mounted a vault
# Args: home mountpoint... (the local veracrypt mount points).
local_vault_status() {
  local home="$1"
  shift
  if symlink_into_mount "$VAULT_NAME" "$home" "$@"; then
    echo mounted
  elif [ -L "$home/$VAULT_NAME" ]; then
    echo dangling
  else
    echo absent
  fi
}

# Placement of a PLAIN side on this node: one rule, shared by
# `vera sync` (which acts on it) and `vera diag sync` (which reports it), as
# container_state_relocated is for containers. Prints one word:
#   vault            the vault's state dir
#   legacy           the default unison dir: an ar* there still names one of
#                    <root>... (plaintext state; refused, and `vera clean`
#                    removes it)
#   no-vault         the default unison dir: this node has no vault
#   no-state-dir     the default unison dir: the vault is mounted but has no
#                    state directory (vera sync never creates one)
#   vault-unmounted  skip: the vault exists but is not mounted
# Decided per ROOT: the vault dir is shared by every plain pair, so an ar*
# there says nothing about this one. <root>... are the pair's resolved roots
# on this node -- one in remote mode, both for an SSD pair, so its two
# archives always land together.
# Args: vault_status home root...
plain_side_placement() {
  local vstat="$1" home="$2" r
  shift 2
  case "$vstat" in
    absent)   echo no-vault; return ;;
    dangling) echo vault-unmounted; return ;;
  esac
  if [ ! -d "$(vault_state_dir "$home")" ]; then
    echo no-state-dir; return
  fi
  for r in "$@"; do
    [ -n "$r" ] || continue
    if legacy_archive_names_root "$r"; then
      echo legacy; return
    fi
  done
  echo vault
}

# The same rule for a PEER's plain side, from remote_d_peer_probe's vault
# fields. <listed> is true when the peer's veracrypt mounted
# list names the vault; a resolving $HOME/vera-state that is not listed is
# treated as not mounted rather than trusted. Prints the same words as
# plain_side_placement.
# Args: vault_kind vault_state_exists reserved legacy_mine listed
# (<reserved> is the probe's field 4, ignored; see remote_d_peer_probe).
peer_plain_placement() {
  local vk="$1" ve="$2" lm="$4" listed="$5"
  if [ "$vk" = link ] && [ "$listed" = true ]; then
    if [ "$lm" = 1 ]; then echo legacy
    elif [ "$ve" = 0 ]; then echo no-state-dir
    else echo vault
    fi
  elif [ "$vk" = link ] || [ "$vk" = dangling ]; then
    echo vault-unmounted
  else
    echo no-vault
  fi
}

# True when $HOME/<name> is the project's mount symlink, which is what makes
# the derivation above land inside a container.
#
# The check is load-bearing, not defensive. `..` is resolved by the kernel
# AFTER the symlink is followed, so for a symlinked container
# $HOME/<name>/.. is the mount point and `.unison` is encrypted. For a PLAIN
# directory directly under $HOME -- which is what every `-d` additional
# directory is -- `..` is $HOME itself, so the same expression silently
# resolves to the plaintext ~/.unison. Measured on the reference deployment:
# `home` carries a cached tuple from `-d home`, is a plain directory, and
# the expression resolved to the plaintext $HOME/.unison. Without this guard
# relocation would write an archive to plaintext while reporting it as
# relocated -- footgun 3's exact shape, silent.
is_container_symlink() {
  [ -L "${2:-$HOME}/$1" ]
}

# 0 when <base>/<name> is a symlink that resolves to <mp>/<name> for one of
# the given veracrypt mount points whose basename is <name> -- the layout
# `vera mount` creates, and the only one where <base>/<name>/.. (the state
# directory's parent) lies inside the container. A symlink pointing anywhere
# else would put "in-container" state in a plaintext directory beside its
# target, so the placement rule in vera sync and vera diag sync uses this
# one test. Args: name base mountpoint...
symlink_into_mount() {
  local name="$1" base="$2" real mp
  shift 2
  [ -L "$base/$name" ] || return 1
  real=$(cd -P "$base/$name" 2>/dev/null && pwd -P) || return 1
  for mp in "$@"; do
    [ "$(basename "$mp")" = "$name" ] || continue
    [ "$(cd -P "$mp/$name" 2>/dev/null && pwd -P)" = "$real" ] && return 0
  done
  return 1
}

# A link target written in any equivalent spelling, normalized lexically:
# a relative target is joined to <base> (the directory holding the link),
# and '//', '/./', a trailing '/.' and trailing slashes are collapsed.
# Never resolved on disk (no realpath, no cd -P): a link to a dismounted
# container dangles, and must still compare equal. '..' is left as written.
# Args: base target. Prints the normalized target.
norm_link_target() {
  # Patterns and replacement in variables: bash 3.2 keeps a backslash
  # escape in a literal replacement, so "${t//\/\//\/}" would leave '\/'.
  local t="$2" sl="/" dsl="//" dot="/./"
  case "$t" in /*) ;; *) t="$1/$t" ;; esac
  while :; do case "$t" in *//*) t="${t//$dsl/$sl}" ;; *) break ;; esac; done
  while :; do case "$t" in */./*) t="${t//$dot/$sl}" ;; *) break ;; esac; done
  case "$t" in */.) t="${t%/.}" ;; esac
  while :; do case "$t" in ?*/) t="${t%/}" ;; *) break ;; esac; done
  printf '%s\n' "$t"
}

# Classify the home link <base>/<name> for container <name>, printing exactly
# one state (docs/spec.md "The home link"):
#   free          no entry at all (a dangling link is not free)
#   ours          a symlink whose target is <base>/mount/<name>/<name>, the
#                 form vera create and vera mount write, in any spelling
#                 norm_link_target equates (relative to <base>, trailing
#                 slash, '//' or '/./'). Compared lexically, never after
#                 realpath, so a dangling link to a dismounted container is
#                 still ours; callers pass the same <base> they write under.
#   foreign-link  a symlink with any other target, dangling or not
#   occupied      a directory, regular file or any other entry
# Read-only. Always returns 0; the state is the output. Args: base name
home_link_state() {
  local base="$1" name="$2" path target
  path="$base/$name"
  if [ -L "$path" ]; then
    target=$(norm_link_target "$base" "$(readlink "$path")")
    if [ "$target" = "$base/mount/$name/$name" ]; then
      echo ours
    else
      echo foreign-link
    fi
  elif [ -e "$path" ]; then
    echo occupied
  else
    echo free
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Clone marker (docs/spec.md "The home link", "Clone marker placement").
#
# A block copy of a container carries the source's <mount>/<name>/.unison,
# whose archives belong to the source's pairs. The copy is marked by the
# plaintext dotfile <volume>/.<name>.vera-clone until its first mount, which
# empties .unison and removes the marker; vera sync refuses a marked name.
# A dotfile because vera mount takes every non-dot file in <volume> as a
# container and cuts its name at the last dot.
# ---------------------------------------------------------------------------
CLONE_MARKER_SUFFIX=".vera-clone"

# Path of the marker for <name> under <volume_path>.
clone_marker_path() {
  printf '%s/.%s%s\n' "$1" "$2" "$CLONE_MARKER_SUFFIX"
}

# POSIX sh fragment listing the marked names under directory $d, one per
# line. Shared by the local and remote listings so both read markers the
# same way.
clone_marker_list_sh() {
  printf '%s\n' 'for f in "$d"/.*'"$CLONE_MARKER_SUFFIX"'; do [ -f "$f" ] || continue; b=${f##*/}; b=${b#.}; printf "%s\n" "${b%'"$CLONE_MARKER_SUFFIX"'}"; done'
}

# Marked names under <volume_path> on this machine, one per line.
clone_marker_names() {
  d="$1" sh -c "$(clone_marker_list_sh)"
}

# Marked names under $HOME/volume on <host>, one per line. Exit status is
# ssh's: non-zero when the peer could not be asked.
remote_clone_marker_names() {
  local script
  script="d=\"\$HOME/volume\"; $(clone_marker_list_sh)"
  ssh -o BatchMode=yes "$1" "sh -c $(shell_quote "$script")"
}

# Reset a cloned container's pair state on its first mount: empty
# <mount_point>/.unison (creating it if absent), then remove the marker.
# The marker goes only after the reset succeeds, so a failed reset is
# retried at the next mount. Args: volume_path name mount_point
clone_marker_reset() {
  local marker state
  marker=$(clone_marker_path "$1" "$2")
  state="$3/.unison"
  [ -f "$marker" ] || return 0
  if [ -d "$state" ]; then
    find "$state" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || return 1
  else
    mkdir -p "$state" || return 1
  fi
  [ -z "$(ls -A "$state" 2>/dev/null)" ] || return 1
  rm -f "$marker"
}

# The two-layer quoted expression every remote channel uses for a container's
# state dir.
#
# $HOME is left for the RESPONDER's shell to expand; the remainder is inert
# via shell_quote. Quoting the whole value instead makes $HOME literal and the
# path never resolves, and `printf %q` is the wrong tool for this round trip
# (it emits bash-specific $'...' for control bytes, assuming the consuming
# shell is bash). One construction, so there is one thing to audit rather than
# three: -servercmd, find_unison_dir <host>, capture_remote_archive_hash and
# remote_state_probe all take their value from here.
remote_state_dir_expr() {
  printf '%s\n' "\"\$HOME\"/$(shell_quote "$(container_state_rel "$1")")"
}

# The -servercmd value that carries $UNISON to the responder inline.
#
# This is footgun 2's resolution (2026-08-16): the client cannot push an
# environment variable to the server as a preference, and over non-interactive
# SSH the responder reports UNISON unset, so without this the responder always
# writes to its own default. No rc file, no SendEnv, and the responder's login
# shell is irrelevant.
remote_servercmd_for_container() {
  printf '%s\n' "env UNISON=$(remote_state_dir_expr "$1") unison"
}

# Count ar* archives in a directory. A missing directory counts 0 -- the same
# answer as present-and-empty, deliberately: both mean "no archive for any
# pair lives here", which is the only question the placement guard asks.
archive_count() {
  local dir="$1"
  [ -d "$dir" ] || { printf '0\n'; return 0; }
  ls "$dir"/ar* 2>/dev/null | wc -l | tr -d ' '
}

# True when an ar* header's six fields (as archive_header_roots prints them:
# root host, root path, then host and path of each synchronizing root) name
# <root> -- as the archive's own root, or as a same-host root of its pair,
# which is how an SSD pair's second local archive names the container. The
# ownership test behind the placement rule below (has this container ever
# synced).
header_fields_name_root() {
  local rh="$1" rp="$2" h1="$3" p1="$4" h2="$5" p2="$6" root="$7"
  [ "$rp" = "$root" ] \
    || { [ "$h1" = "$rh" ] && [ "$p1" = "$root" ]; } \
    || { [ "$h2" = "$rh" ] && [ "$p2" = "$root" ]; }
}

# True when this node's default unison directory holds an ar* whose header
# names the container's current resolved root: the container has synced
# from here before, whatever ~/.vera-sync says.
legacy_archive_names_container() {
  local name="$1" home="${2:-$HOME}" root
  root=$(cd -P "$home/$name" 2>/dev/null && pwd -P) || return 1
  legacy_archive_names_root "$root"
}

# The same test for an already-resolved root: used for a plain
# side, whose roots are not all reached as $HOME/<name> (an SSD pair's second
# root is on the SSD).
legacy_archive_names_root() {
  local root="$1" dir f hdr rh rp h1 p1 h2 p2
  [ -n "$root" ] || return 1
  dir=$(find_unison_dir)
  [ -d "$dir" ] || return 1
  for f in "$dir"/ar*; do
    [ -f "$f" ] || continue
    hdr=$(archive_header_roots "$f") || continue
    # Read field by field: a host may be empty, and word-splitting would
    # collapse it and shift every field after it.
    {
      IFS= read -r rh; IFS= read -r rp
      IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2
    } <<< "$hdr"
    header_fields_name_root "$rh" "$rp" "$h1" "$p1" "$h2" "$p2" "$root" && return 0
  done
  return 1
}

# Per-side placement rule for THIS node (introduced in v2.2.0, reworked in v2.3.0, Stage
# B, decided from archive CONTENTS only since v3.0.0): a container's unison
# state is relocated when its internal-sibling state directory exists and
# either holds an ar*, or no ar* in the default unison directory names this
# container's root (a first sync: relocated by construction). An empty state
# directory with such a legacy ar* is NOT relocated -- the container has
# synced from here before and its archive has not moved yet. `vera mount`
# creates the directory for every container, so its existence alone never
# signals relocation.
#
# The last-sync record (~/.vera-sync) is deliberately not consulted
# (docs/spec.md Decision 2026-12-03). It is per name and holds only the
# latest target, so under the lock close it would refuse the first sync of a
# NEW pairing for a container that has synced elsewhere before; and its
# absence proves nothing (deleted, never restored, a node that only
# responds). The archives themselves are the only evidence of a prior sync.
#
# One rule, shared by `vera sync` (which acts on it -- since v3.0.0 by
# refusing anything but 0) and `vera diag sync` (which reports it). Caller
# must have established that <name> is a container symlink. Returns:
#   0  relocated (or a first sync)
#   1  lagging: an ar* naming this container is still in the default dir
#   2  no state directory
container_state_relocated() {
  local name="$1" home="${2:-$HOME}" state_dir
  state_dir=$(container_state_dir "$name" "$home")
  [ -d "$state_dir" ] || return 2
  [ "$(archive_count "$state_dir")" -gt 0 ] && return 0
  legacy_archive_names_container "$name" "$home" && return 1
  return 0
}

# Remote half of the same rule, from a remote_state_probe reply
# ("<exists> <state_ar> <legacy_ar> [<reserved> [<legacy_mine>]]"): the peer
# is relocated when its state directory holds an ar*, or when it exists and
# no legacy ar* names the peer's own root for this container (field 5): a
# first sync, relocated by construction. Returns 0 when relocated, 1 when
# lagging (field 5 set), 2 when the reply is unreadable, and 4 when the peer
# has no state directory at all -- since v3.0.0 unison creating it there is
# the failure, not the fix. (3 is no longer returned: it reported an
# interrupted state move, a check dropped in v3.1.0.)
#
# Archive contents only, as on the local side: the record is ours, not the
# peer's, and is not consulted (docs/spec.md Decision 2026-12-03). <name> is
# kept for the callers' symmetry with container_state_relocated. Field 4 is
# reserved and ignored whatever its value; a reply without field 5 reads as
# no legacy archive of this container (the probe shape before that field).
peer_state_relocated() {
  local probe="$2" ex sc lc _reserved lm
  read -r ex sc lc _reserved lm <<< "$probe"
  [[ "${ex:-}" =~ ^[01]$ && "${sc:-}" =~ ^[0-9]+$ && "${lc:-}" =~ ^[0-9]+$ ]] || return 2
  [[ "${lm:-0}" =~ ^[01]$ ]] || return 2
  [ "$sc" -gt 0 ] && return 0
  [ "$ex" -eq 0 ] && return 4
  [ "${lm:-0}" -eq 1 ] && return 1
  return 0
}

# ---------------------------------------------------------------------------
# Archive identification
# ---------------------------------------------------------------------------

# Read the root identification from an ar* header (measured against real unison,
# tests/verification/vu_088_archive_rename_probe.sh):
#   line 1: Unison archive format <N>
#   line 2: Archive for root //<host>//<path> synchronizing roots
#           //<host>//<path1>, //<host>//<path2>
# The header is plaintext at the start of an otherwise binary file. On
# success prints six lines -- root host, root path, then host and path of
# each synchronizing root -- and returns 0. Returns 1 for anything else (not
# an archive, an unknown layout, a root that is not one of the pair), so a
# caller can refuse to move what it cannot positively identify. Never runs
# unison: `-showarchive` performs a full sync.
archive_header_roots() {
  local f="$1" l1="" l2="" re
  { IFS= read -r l1 && IFS= read -r l2; } < <(LC_ALL=C head -c 65536 "$f" 2>/dev/null) || return 1
  # Byte semantics for the match; `local` restores the caller's locale.
  local LC_ALL=C
  [[ "$l1" =~ ^Unison\ archive\ format\ [0-9]+$ ]] || return 1
  re='^Archive for root //([^/ ]*)/(/.*) synchronizing roots //([^/ ]*)/(/.*), //([^/ ]*)/(/.*)$'
  [[ "$l2" =~ $re ]] || return 1
  local rh="${BASH_REMATCH[1]}" rp="${BASH_REMATCH[2]}"
  local h1="${BASH_REMATCH[3]}" p1="${BASH_REMATCH[4]}"
  local h2="${BASH_REMATCH[5]}" p2="${BASH_REMATCH[6]}"
  # The archive's own root is always one of the pair; anything else is a
  # layout this parser does not understand.
  if ! { [ "$rh" = "$h1" ] && [ "$rp" = "$p1" ]; } \
     && ! { [ "$rh" = "$h2" ] && [ "$rp" = "$p2" ]; }; then
    return 1
  fi
  printf '%s\n' "$rh" "$rp" "$h1" "$p1" "$h2" "$p2"
}

# ---------------------------------------------------------------------------
# Residue sorting helpers and orphan detection
# ---------------------------------------------------------------------------
#
# Shared by `vera clean` (bin/clean_state.sh) and `vera delete`. The sorting
# helpers moved here unchanged from clean_state.sh; they key on $HOME, and on
# $HOME_REAL when the caller has set it (computed otherwise).

# $HOME with symlinks resolved: the caller's $HOME_REAL when set.
vera_home_real() {
  if [ -n "${HOME_REAL:-}" ]; then
    printf '%s\n' "$HOME_REAL"
  else
    (cd -P "$HOME" 2>/dev/null && pwd -P) || printf '%s\n' "$HOME"
  fi
}

# The local veracrypt mount points, one per line (the last field of each
# `veracrypt --text --list` line with at least four fields).
vc_local_mountpoints() {
  local line
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -ge 4 ] && printf '%s\n' "${!#}"
  done < <(veracrypt --text --list 2>/dev/null)
  return 0
}

# True when <dir> holds a container file named <name> (no extension or any).
container_file_in() {
  local dir="$1" name="$2" f
  [ -f "$dir/$name" ] && return 0
  for f in "$dir/$name".*; do [ -f "$f" ] && return 0; done
  return 1
}

# True when <path> (existing) resolves inside a mounted veracrypt container.
# Reads the caller's VC_MPS array (the local mount points, as
# vc_local_mountpoints prints them).
inside_mount() {
  local real mp mreal
  real=$(cd -P "$1" 2>/dev/null && pwd -P) || return 1
  for mp in ${VC_MPS+"${VC_MPS[@]}"}; do
    mreal=$(cd -P "$mp" 2>/dev/null && pwd -P) || continue
    case "$real" in "$mreal"|"$mreal"/*) return 0 ;; esac
  done
  return 1
}

# True when <root> is a container root: inside a mounted container, or
# container-shaped -- <base>/<mountdir>/<name>/<name> -- with the layout
# `vera mount` creates (mount dir named `mount`) or a known container of
# that name ($HOME/<name> link, or a container file under <base>/volume or
# $HOME/volume). Mounted or not: v3 never uses plaintext state for either.
# Reads VC_MPS (see inside_mount).
root_is_container() {
  local root="$1" leaf parent mdir base
  [ -d "$root" ] && inside_mount "$root" && return 0
  leaf=$(basename "$root"); parent=$(dirname "$root")
  [ "$leaf" = "$(basename "$parent")" ] || return 1
  mdir=$(dirname "$parent"); base=$(dirname "$mdir")
  [ "$(basename "$mdir")" = mount ] && return 0
  [ -L "$HOME/$leaf" ] && return 0
  container_file_in "$base/volume" "$leaf" && return 0
  container_file_in "$HOME/volume" "$leaf" && return 0
  return 1
}

# For a root that does not exist: print why it may come back and return 0,
# or return 1 when vera can rule that out (the root is provably gone).
root_may_return() {
  local root="$1" v top hr
  hr=$(vera_home_real)
  case "$root" in
    /*) ;;
    *) echo "root is not an absolute path"; return 0 ;;
  esac
  case "$root" in
    /Volumes/*)
      v="${root#/Volumes/}"; v="/Volumes/${v%%/*}"
      [ -d "$v" ] || { echo "volume $v is not attached"; return 0; } ;;
  esac
  case "$root" in
    "$HOME"/Library/CloudStorage/*|"$hr"/Library/CloudStorage/*)
      echo "cloud storage may be offline"; return 0 ;;
  esac
  top="${root#/}"; top="/${top%%/*}"
  [ -d "$top" ] || { echo "$top is not present"; return 0; }
  return 1
}

# Print the name under which vera syncs the plain-directory root <root>, or
# return 1 when vera does not manage it: $HOME/<name> itself, the target of
# a $HOME/<name> symlink (a `-d` name that links elsewhere), or an SSD's
# /Volumes/<ssd>/<name>. A link into cloud storage is matched on its target
# text, never resolved (resolving a cloud-storage path can stall).
managed_root_name() {
  local root="$1" e t r rest hr
  hr=$(vera_home_real)
  case "$root" in
    "$hr"/*/*|"$HOME"/*/*) ;;
    "$hr"/?*)   printf '%s\n' "${root#"$hr"/}"; return 0 ;;
    "$HOME"/?*) printf '%s\n' "${root#"$HOME"/}"; return 0 ;;
  esac
  case "$root" in
    /Volumes/*/*)
      rest="${root#/Volumes/}"; rest="${rest#*/}"
      case "$rest" in */*|"") ;; *) printf '%s\n' "$rest"; return 0 ;; esac ;;
  esac
  for e in "$HOME"/* "$HOME"/.[!.]*; do
    [ -L "$e" ] || continue
    t=$(readlink "$e") || continue
    case "$t" in /*) ;; *) t="$hr/$t" ;; esac
    if [ "$t" = "$root" ]; then basename "$e"; return 0; fi
    case "$t" in */Library/CloudStorage/*) continue ;; esac
    r=$(cd -P "$e" 2>/dev/null && pwd -P) || continue
    if [ "$r" = "$root" ]; then basename "$e"; return 0; fi
  done
  return 1
}

# vera_orphans <base> [<name>...]
#
# Report vera's orphaned leftovers under <base> (the local $HOME in v3.2.0;
# kept a parameter so SSD and remote variants can follow). Read-only: it
# never deletes, moves or runs unison, and reads archive roots from headers
# (archive_header_roots), never `-showarchive`.
#
# <name>... restricts the report to those container / `-d` names; with none,
# everything under <base> is inspected. A vault-not-mounted line is printed
# whatever the filter, because it means the vault was not inspected at all.
#
# Output: one line per finding, six TAB-separated fields, "-" for an empty
# field, in a stable order (symlinks, then mount dirs, then the vault; each
# in C-locale glob order):
#
#   <class> TAB <name> TAB <path> TAB <root> TAB <peer> TAB <note>
#
#   dangling-symlink              <base>/<name>, a symlink whose target text
#                                 is <base>/mount/<name>/<name>, with no
#                                 container file in <base>/volume and that
#                                 container not mounted. root/peer "-".
#   empty-mount-dir               <base>/mount/<name>, an empty directory
#                                 with no container file and nothing mounted
#                                 on it. root/peer "-".
#   vault-archive-gone-container  an ar* in the mounted vault's state dir
#                                 whose own root is container-shaped
#                                 (.../mount/<name>/<name>), does not exist,
#                                 and has no container file left.
#   vault-archive-gone-plain      an ar* there whose own root is a plain
#                                 directory that no longer exists. <name> is
#                                 managed_root_name's answer, or "-".
#   root-may-return               an ar* there whose own root is missing but
#                                 may come back (root_may_return); <note> is
#                                 why. Not provably gone: never delete it.
#   vault-not-mounted             the vault exists (link or container file)
#                                 but is not mounted; <path> is
#                                 <base>/vera-state, <name> is vera-state.
#
# For archive classes <path> is the ar* file, in the vault state dir's
# resolved form (its fp*/sc* with the same hash travel with it), <root> its own root and <peer> the other root as
# //host/path. An archive whose root exists, whose container file is still
# present (merely unmounted), or whose header is not recognized is not
# reported. Paths containing a TAB or newline are not supported. Returns 0.
vera_orphans() {
  local base="$1"
  shift
  local LC_ALL=C
  local names=("$@")
  local VC_MPS=() mp n e t d f hdr why name
  local rh rp h1 p1 h2 p2 peer leaf parent rbase vstat vdir base_real
  base_real=$(cd -P "$base" 2>/dev/null && pwd -P) || base_real="$base"
  while IFS= read -r mp; do
    [ -n "$mp" ] && VC_MPS+=("$mp")
  done < <(vc_local_mountpoints)

  _orphan_emit() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "${2:--}" "${3:--}" "${4:--}" "${5:--}" "${6:--}"
  }
  _orphan_wanted() {
    local w
    [ ${#names[@]} -eq 0 ] && return 0
    for w in "${names[@]}"; do [ "$w" = "$1" ] && return 0; done
    return 1
  }
  _orphan_mounted_on() {  # <dir>: true when a mount point resolves to it
    local real mreal mp
    real=$(cd -P "$1" 2>/dev/null && pwd -P) || return 1
    for mp in ${VC_MPS+"${VC_MPS[@]}"}; do
      mreal=$(cd -P "$mp" 2>/dev/null && pwd -P) || continue
      [ "$mreal" = "$real" ] && return 0
    done
    return 1
  }

  # 1. <base>/<name> symlinks into a container whose file is gone.
  local cands=()
  if [ ${#names[@]} -gt 0 ]; then
    cands=("${names[@]}")
  else
    for e in "$base"/* "$base"/.[!.]*; do
      [ -L "$e" ] && cands+=("$(basename "$e")")
    done
  fi
  for n in ${cands+"${cands[@]}"}; do
    e="$base/$n"
    [ -L "$e" ] || continue
    t=$(readlink "$e") || continue
    t=$(norm_link_target "$base" "$t")
    case "$t" in
      "$base/mount/$n/$n"|"$base_real/mount/$n/$n") ;;
      *) continue ;;
    esac
    container_file_in "$base/volume" "$n" && continue
    symlink_into_mount "$n" "$base" ${VC_MPS+"${VC_MPS[@]}"} && continue
    _orphan_emit dangling-symlink "$n" "$e" - - "container file gone from $base/volume"
  done

  # 2. Empty <base>/mount/<name> with no container file, nothing mounted.
  cands=()
  if [ ${#names[@]} -gt 0 ]; then
    cands=("${names[@]}")
  else
    for d in "$base/mount"/* "$base/mount"/.[!.]*; do
      [ -d "$d" ] && [ ! -L "$d" ] && cands+=("$(basename "$d")")
    done
  fi
  for n in ${cands+"${cands[@]}"}; do
    d="$base/mount/$n"
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    container_file_in "$base/volume" "$n" && continue
    _orphan_mounted_on "$d" && continue
    [ -z "$(ls -A "$d" 2>/dev/null)" ] || continue
    _orphan_emit empty-mount-dir "$n" "$d" - - "no container file in $base/volume and nothing mounted"
  done

  # 3. Archives in the mounted vault whose own root is provably gone.
  vstat=$(local_vault_status "$base" ${VC_MPS+"${VC_MPS[@]}"})
  if [ "$vstat" != mounted ]; then
    if [ "$vstat" = dangling ] || container_file_in "$base/volume" "$VAULT_NAME"; then
      _orphan_emit vault-not-mounted "$VAULT_NAME" "$base/$VAULT_NAME" - - "state vault not mounted; its archives were not inspected"
    fi
    return 0
  fi
  vdir=$(vault_state_dir "$base")
  vdir=$(cd -P "$vdir" 2>/dev/null && pwd -P) || return 0
  for f in "$vdir"/ar*; do
    [ -f "$f" ] || continue
    hdr=$(archive_header_roots "$f") || continue
    { IFS= read -r rh; IFS= read -r rp; IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2; } <<< "$hdr"
    if [ "$h1" = "$rh" ] && [ "$p1" = "$rp" ]; then peer="//$h2/$p2"; else peer="//$h1/$p1"; fi
    [ -e "$rp" ] && continue
    leaf=$(basename "$rp"); parent=$(dirname "$rp")
    rbase=""
    if [ "$leaf" = "$(basename "$parent")" ] \
       && [ "$(basename "$(dirname "$parent")")" = mount ]; then
      rbase=$(dirname "$(dirname "$parent")")
      name="$leaf"
    else
      name=$(managed_root_name "$rp") || name="-"
    fi
    _orphan_wanted "$name" || continue
    if why=$(root_may_return "$rp"); then
      _orphan_emit root-may-return "$name" "$f" "$rp" "$peer" "$why"
      continue
    fi
    if [ -n "$rbase" ]; then
      container_file_in "$rbase/volume" "$leaf" && continue
      container_file_in "$base/volume" "$leaf" && continue
      _orphan_emit vault-archive-gone-container "$name" "$f" "$rp" "$peer" "container file gone; root no longer exists"
    else
      _orphan_emit vault-archive-gone-plain "$name" "$f" "$rp" "$peer" "plain root no longer exists"
    fi
  done
  return 0
}

# The facts line for one vera_orphans finding, shared by `vera clean` (its
# orphaned class) and `vera diag sync` (its residue section) so both say the
# same thing. Args: the six vera_orphans fields.
orphan_reason() {  # <class> <name> <path> <root> <peer> <note>
  local what
  case "$1" in
    dangling-symlink) echo "dangling link to container '$2': $6" ;;
    empty-mount-dir)  echo "empty mount directory of container '$2': $6" ;;
    vault-archive-gone-container)
      echo "state vault archive of container '$2': root $4 no longer exists (pair: $5)" ;;
    vault-archive-gone-plain)
      what="plain directory"
      [ "$2" != - ] && what="plain directory '$2'"
      echo "state vault archive of $what: root $4 no longer exists (pair: $5)" ;;
    root-may-return)  echo "root $4 (pair: $5): $6; left in place (root may return)" ;;
    vault-not-mounted) echo "$6" ;;
    *) echo "$6" ;;
  esac
}

# Probe a peer's state for one container in a single round trip (the
# responder-side carry-forward): whether its state directory exists, how many
# ar* it holds, how many ar* remain in its legacy unison directory, and
# whether the legacy directory holds an ar* of THIS container. Prints
# `<exists:0|1> <state_ar_count> <legacy_ar_count> 0 <legacy_mine:0|1>`;
# empty on ssh failure. Field 4 is a reserved constant 0 (it once flagged an
# interrupted state move, a check dropped in v3.1.0), kept so legacy_mine
# stays field 5.
#
# legacy_mine: some legacy ar* has, as line 2 of its header, "Archive for
# root //<host>/<R> synchronizing roots ...", where <R> is the peer's own
# resolved root for the container (`cd -P` through its mount symlink, which
# is what unison records). The archive's own root, not either synchronizing
# root: the peer's archive for a pair always names the peer's side as its
# own. This is the peer-side half of "a missing cached tuple is not proof of
# a first sync" (see peer_state_relocated).
#
# All facts in one connection because the responder-side guard needs them
# together and ssh latency dominates. The legacy cascade here deliberately does
# NOT consult the peer's $UNISON: under relocation the only thing that sets
# UNISON on the responder is our own -servercmd, so reading it back would
# report our dictation as if it were the peer's prior state.
remote_state_probe() {
  local host="$1"
  local dictated_expr name_q
  dictated_expr=$(remote_state_dir_expr "$2")
  name_q=$(shell_quote "$2")
  ssh -o BatchMode=yes "$host" "
    d=$dictated_expr
    if [ -d \"\$d\" ]; then ex=1; sc=\$(ls \"\$d\"/ar* 2>/dev/null | wc -l | tr -d ' '); else ex=0; sc=0; fi
    if [ -d \"\$HOME/.unison\" ]; then
      l=\"\$HOME/.unison\"
    elif [ \"\$(uname)\" = Darwin ]; then
      l=\"\$HOME/Library/Application Support/Unison\"
    else
      l=\"\$HOME/.unison\"
    fi
    lc=\$(ls \"\$l\"/ar* 2>/dev/null | wc -l | tr -d ' ')
    lm=0
    r=\$(cd -P \"\$HOME\"/$name_q 2>/dev/null && pwd -P)
    if [ -n \"\$r\" ]; then
      for f in \"\$l\"/ar*; do
        [ -f \"\$f\" ] || continue
        h=\$(head -c 65536 \"\$f\" 2>/dev/null | LC_ALL=C sed -n 2p)
        case \"\$h\" in
          \"Archive for root //\"*\"/\$r synchronizing roots \"*) lm=1; break ;;
        esac
      done
    fi
    printf '%s %s %s 0 %s\n' \"\$ex\" \"\$sc\" \"\$lc\" \"\$lm\"
  "
}

# Everything the initiator needs about a `-d` peer, in ONE round trip
# (superseding the earlier remote_root_kind): what the peer's
# $HOME/<name> is -- link (a resolving symlink, a mounted container's mount
# symlink), dangling, dir (a plain directory) or none -- and the facts D5/D6
# place a plain peer side by. Prints
#   <kind> <vault> <vault_state_exists:0|1> 0 <legacy_mine:0|1>
# and returns 0, where <vault> is what the peer's $HOME/vera-state is:
#   link      a symlink that resolves to a directory (a mounted vault)
#   dangling  a symlink that does not resolve (vault exists, not mounted)
#   other     something that is not a symlink -- never treated as a vault,
#             since dictating it would put state in a plaintext directory
#   none      nothing there (the peer has never mounted a vault)
# legacy_mine is remote_state_probe's field 5 for this root: some ar* in the
# peer's default unison dir has the peer's resolved root for <name> as its own
# root, so the peer's half of the pair has not moved yet.
#
# Returns 1, printing nothing, when the peer cannot be asked or the reply is
# not understood; callers skip the repo (the peer's archive location is
# unknown). The name goes through shell_quote.
remote_d_peer_probe() {
  local host="$1" name_q vault_expr reply
  name_q=$(shell_quote "$2")
  vault_expr=$(remote_state_dir_expr "$VAULT_NAME")
  reply=$(ssh -o BatchMode=yes "$host" "
    p=\"\$HOME\"/$name_q
    if [ -L \"\$p\" ]; then
      if [ -d \"\$p\" ]; then k=link; else k=dangling; fi
    elif [ -d \"\$p\" ]; then
      k=dir
    else
      k=none
    fi
    v=\"\$HOME\"/$VAULT_NAME
    if [ -L \"\$v\" ]; then
      if [ -d \"\$v\" ]; then vk=link; else vk=dangling; fi
    elif [ -e \"\$v\" ]; then
      vk=other
    else
      vk=none
    fi
    d=$vault_expr
    if [ \"\$vk\" = link ] && [ -d \"\$d\" ]; then ve=1; else ve=0; fi
    if [ -d \"\$HOME/.unison\" ]; then
      l=\"\$HOME/.unison\"
    elif [ \"\$(uname)\" = Darwin ]; then
      l=\"\$HOME/Library/Application Support/Unison\"
    else
      l=\"\$HOME/.unison\"
    fi
    lm=0
    r=\$(cd -P \"\$p\" 2>/dev/null && pwd -P)
    if [ -n \"\$r\" ]; then
      for f in \"\$l\"/ar*; do
        [ -f \"\$f\" ] || continue
        h=\$(head -c 65536 \"\$f\" 2>/dev/null | LC_ALL=C sed -n 2p)
        case \"\$h\" in
          \"Archive for root //\"*\"/\$r synchronizing roots \"*) lm=1; break ;;
        esac
      done
    fi
    printf '%s %s %s 0 %s\n' \"\$k\" \"\$vk\" \"\$ve\" \"\$lm\"
  ") || return 1
  local k vk ve vm lm extra
  read -r k vk ve vm lm extra <<< "$reply"
  case "$k" in link|dangling|dir|none) ;; *) return 1 ;; esac
  case "$vk" in link|dangling|other|none) ;; *) return 1 ;; esac
  [[ "$ve" =~ ^[01]$ && "$vm" =~ ^[01]$ && "$lm" =~ ^[01]$ && -z "$extra" ]] || return 1
  printf '%s %s %s %s %s\n' "$k" "$vk" "$ve" "$vm" "$lm"
}

# Read the last assignment of a scalar preference from a unison profile.
#
# Grammar, all empirically established in the state-relocation design probes:
#   - a value is raw to end-of-line: quotes are NOT stripped and `#` does not
#     start a trailing comment
#   - surrounding whitespace is trimmed
#   - last assignment wins
#   - a value set in an `include`d profile also takes effect -- NOT followed
#     here, and warn_state_paths_outside_container says so rather than
#     pretending its answer is complete
profile_pref_value() {
  local profile="$1" pref="$2"
  [ -f "$profile" ] || return 0
  awk -v p="$pref" '
    /^[[:space:]]*#/ { next }
    {
      if (match($0, "^[[:space:]]*" p "[[:space:]]*=")) {
        v = substr($0, RSTART + RLENGTH)
        gsub(/^[[:space:]]+/, "", v)
        gsub(/[[:space:]]+$/, "", v)
        last = v
        found = 1
      }
    }
    END { if (found) print last }
  ' "$profile"
}

# Resolve a unison path preference. A relative value resolves against the
# UNISON DIRECTORY by literal string concatenation -- not cwd, not $HOME --
# and a leading tilde is NOT expanded (it becomes a literal path component).
# Both measured.
resolve_profile_path() {
  local unison_dir="$1" value="$2"
  [ -n "$value" ] || return 0
  case "$value" in
    /*) printf '%s\n' "$value" ;;
    *)  printf '%s\n' "$unison_dir/$value" ;;
  esac
}

# Canonicalize as much of a path as exists, re-appending the rest. Needed
# because the paths being judged below are often not created yet, so `cd` +
# `pwd -P` cannot be applied to the whole thing -- and comparing uncanonical
# paths is how a /Users/<login> vs /Users/<canonical> mount alias produces a
# wrong answer.
resolve_existing_prefix() {
  local p="$1" tail=""
  while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -e "$p" ]; do
    tail="/$(basename "$p")$tail"
    p=$(dirname "$p")
  done
  if [ -d "$p" ]; then
    printf '%s\n' "$(cd "$p" && pwd -P)$tail"
  else
    printf '%s\n' "$1"
  fi
}

# Warn when a state path the operator can redirect resolves OUTSIDE the
# container.
#
# Relocation covers the archive and, by default, the backup directory
# ($UNISON/backup) for free, and under the baseline's `log = false` the logfile
# drops out of the set entirely. What is left is three documented extension
# points that can put plaintext back outside the container:
#
#   UNISONBACKUPDIR (env) > backupdir (preference) > $UNISON/backup
#   logfile (preference), when logging has been re-enabled
#
# backupdir is the sharp one: it holds previous file CONTENTS, not just names,
# which makes it a larger exposure than the archive this issue was opened
# about. A warning rather than a refusal -- the operator used a documented
# extension point and is entitled to -- but silently reintroducing the leak
# the relocation exists to close is not acceptable either.
#
# Args: <state_dir> <container_root>. Returns 0 always; prints warnings.
warn_state_paths_outside_container() {
  local state_dir="$1" container_root="$2"
  local profile="$state_dir/vera-sync.prf"
  local root_real
  root_real=$(resolve_existing_prefix "$container_root")

  _warn_if_outside() {
    local label="$1" value="$2" resolved
    [ -n "$value" ] || return 0
    resolved=$(resolve_profile_path "$state_dir" "$value")
    resolved=$(resolve_existing_prefix "$resolved")
    case "$resolved" in
      "$root_real"|"$root_real"/*) return 0 ;;
    esac
    warn_msg "$label resolves outside the container: '$resolved'."
    warn_msg "That path holds plaintext describing encrypted content and is not covered by the relocation."
  }

  _warn_if_outside "UNISONBACKUPDIR" "${UNISONBACKUPDIR:-}"
  _warn_if_outside "profile preference 'backupdir'" "$(profile_pref_value "$profile" backupdir)"

  # The logfile term exists only for a profile that re-enabled logging: with
  # `log = false` no file is created and an unwritable or nonexistent logfile
  # path is completely inert (measured).
  local log_pref
  log_pref=$(profile_pref_value "$profile" log)
  if [ "$log_pref" != "false" ]; then
    _warn_if_outside "profile preference 'logfile'" "$(profile_pref_value "$profile" logfile)"
    if [ -z "$log_pref" ]; then
      warn_msg "Profile '$profile' does not set 'log = false'; unison's log defaults to on."
      warn_msg "Run 'vera diag profile' to see which baseline preferences this profile is missing."
    fi
  fi

  unset -f _warn_if_outside
}
# Example function to build unison flags if sync script uses them
build_unison_flags() {
  local flags=()

  # Slow check?
  if [ "${SLOW_CHECK:-false}" = true ]; then
    flags+=("-fastcheck false")
  else
    flags+=("-fastcheck true")
  fi

  # Quiet => -silent
  if [ "${QUIET_MODE:-false}" = true ]; then
    flags+=("-silent")
  fi

  # Basic unison flags
  flags+=("-auto" "-ui" "text")

  # ignore patterns now live in the managed vera-sync.prf profile
  # (seeded by write_baseline_profile), not as command-line ignore flags.

  echo "${flags[@]}"
}


# ---------------------------------------------------------------------------
# Container sizing (shared with a future resize and the cross-machine create cases)
#
# The rule comes from the HFS+ / ditto probe
# (tests/verification/vu_158_hfs_ditto_probe.sh):
#
#   need      = sum over regular files and symlinks of the apparent size
#               rounded up to 4096 (a hard-linked file once)
#             + 1024 per entry (every name, the root included)
#             + extended attribute bytes (resource forks included)
#   container = the larger of need x 1.25 and need + 64M, rounded up to a
#               whole M
#
# Apparent size, not allocated size: a sparse file on APFS expands to its
# full length on HFS+. A symlink's target lives in a data fork on HFS+, so
# it takes a block. Small xattrs cost no measurable space but are counted
# at their byte size; the per-entry allowance and the headroom absorb the
# rest. macOS only (stat -f, ls -@).
# ---------------------------------------------------------------------------

VERA_SIZE_BLOCK=4096
VERA_SIZE_PER_ENTRY=1024
VERA_SIZE_FLOOR_MB=64

# Measure a directory tree for a container fill. Prints one line:
#   <need> <data> <entries> <xattr>
# all in bytes except <entries>, a count. Returns 1 (message on stderr)
# when <root> is not a directory or the walk could not read every entry;
# a partial measure is never printed.
vera_tree_measure() {
  local root="$1"
  if [ ! -d "$root" ]; then
    error_msg "vera_tree_measure: not a directory: $root"
    return 1
  fi
  local tmp rc data_line xattr fmt all one
  tmp=$(mktemp "${TMPDIR:-/tmp}/vera_measure.XXXXXX") || return 1
  # Hard links are keyed by device and inode, but BSD stat's %d costs about
  # 1.3 ms per entry (40s for 30k files, measured) while the other fields
  # are near free. A tree on one filesystem has one device, so print a
  # constant in its place; only a tree that crosses a mount pays for %d.
  all=$(find "$root" 2>/dev/null | wc -l)
  one=$(find "$root" -xdev 2>/dev/null | wc -l)
  if [ "$all" -eq "$one" ]; then
    fmt='%Sp 0 %i %l %z'
  else
    fmt='%Sp %d %i %l %z'
  fi
  # stat prints no names, so no name byte (newline included) can break
  # the parse. %Sp's first character is the type: - file, d dir, l link.
  find "$root" -exec stat -f "$fmt" {} + > "$tmp"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp"
    error_msg "vera_tree_measure: could not read every entry under $root"
    return 1
  fi
  data_line=$(awk -v blk="$VERA_SIZE_BLOCK" '
    { entries++
      t = substr($1, 1, 1)
      if (t != "-" && t != "l") next
      if (t == "-" && $4 > 1) { k = $2 ":" $3; if (k in seen) next; seen[k] = 1 }
      data += int(($5 + blk - 1) / blk) * blk }
    END { printf "%.0f %d\n", data, entries }' "$tmp")
  rm -f "$tmp"
  # ls -l@ lists each xattr on its own line as <tab>name<tab>  size.
  xattr=$(find "$root" -exec ls -ld@ {} + 2>/dev/null | awk -F'\t' '
    /^\t/ { n = $NF; gsub(/ /, "", n); if (n ~ /^[0-9]+$/) x += n }
    END { printf "%.0f\n", x }')
  local data entries
  read -r data entries <<EOM
$data_line
EOM
  local need=$(( data + entries * VERA_SIZE_PER_ENTRY + xattr ))
  echo "$need $data $entries $xattr"
}

# Container size in whole M for a need in bytes: the larger of need x 1.25
# and need + 64M, rounded up.
vera_size_for_need() {
  local need="$1"
  local mib=1048576
  local scaled=$(( (need * 5 + 3) / 4 ))
  local floored=$(( need + VERA_SIZE_FLOOR_MB * mib ))
  local want=$scaled
  [ "$floored" -gt "$want" ] && want=$floored
  echo $(( (want + mib - 1) / mib ))
}

# Bytes for a veracrypt --size value: a whole number with an optional
# K, M, G or T suffix (binary units, either case), bare = bytes. Returns 1
# on anything else.
vera_size_bytes() {
  local v="$1" n mult
  case "$v" in
    *[kK]) n="${v%?}"; mult=1024 ;;
    *[mM]) n="${v%?}"; mult=1048576 ;;
    *[gG]) n="${v%?}"; mult=1073741824 ;;
    *[tT]) n="${v%?}"; mult=1099511627776 ;;
    *)     n="$v";     mult=1 ;;
  esac
  case "$n" in
    ''|*[!0-9]*) return 1 ;;
  esac
  echo $(( 10#$n * mult ))
}

# ---------------------------------------------------------------------------
# Tree fill: pre-scan, copy, verify (shared with the cross-machine create cases)
#
# From the HFS+ / ditto probe: ditto carries modes, whole-second mtimes,
# xattrs, resource forks, ACLs, BSD flags, hard links and symlinks into a
# Journaled HFS+ volume. It blocks forever on a FIFO and drops sockets,
# devices, unreadable entries and files whose own ACL denies delete, so the
# pre-scan refuses those before anything is created. It does not carry
# setuid, setgid or sticky bits, or inherited ACL entries; the verify
# reports those as
# not carried rather than as a failure.
#
# Report lines from the pre-scan and the verify are tab-separated:
#   <kind>\t<path>[\t<detail>]
# with any newline in a path shown as '?'. Paths in the verify are relative
# to the tree root and start with "./" ("." is the root itself).
# ---------------------------------------------------------------------------

# List the entries under <root> that a fill cannot carry. Prints one line
# per offender: fifo, socket, device, unreadable, or acl-deny-delete (a
# regular file whose own ACL denies delete; the same ACL on a directory is
# fine, macOS puts it on ~/Documents). Symlinks are never followed.
# Returns 0 when there is nothing to report, 1 when something was listed,
# 2 when <root> is not a directory. Writes nothing to disk.
vera_tree_prescan() {
  local root="${1:-}"
  if [ ! -d "$root" ] || [ -L "$root" ]; then
    error_msg "vera_tree_prescan: not a directory: $root"
    return 2
  fi
  local out
  # One walk for type and access(2) checks, which honour ACLs. An entry
  # find cannot descend into is listed by its own name (unreadable), so the
  # walk's own errors carry nothing the report lacks.
  out=$(
    find "$root" -exec sh -c '
      for f; do
        [ -L "$f" ] && continue
        k=
        if [ -p "$f" ]; then k=fifo
        elif [ -S "$f" ]; then k=socket
        elif [ -b "$f" ] || [ -c "$f" ]; then k=device
        elif [ -d "$f" ]; then { [ -r "$f" ] && [ -x "$f" ]; } || k=unreadable
        else [ -r "$f" ] || k=unreadable
        fi
        [ -n "$k" ] && printf "%s\t%s\n" "$k" "$(printf "%s" "$f" | tr "\n" "?")"
      done
      exit 0' sh {} + 2>/dev/null
    # ls -lne: an entry line, then one " N: <id> [inherited] allow|deny
    # <perms>" line per ACL entry. Eight fields precede the name.
    find "$root" -type f -exec env LC_ALL=C ls -ldne {} + 2>/dev/null | awk '
      /^-/ { cur = $0
             sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "", cur)
             next }
      /^ [0-9]+: / && / deny / && /[ ,]delete([ ,]|$)/ {
             if (!(cur in done)) { print "acl-deny-delete\t" cur; done[cur] = 1 } }'
  )
  [ -z "$out" ] && return 0
  printf '%s\n' "$out"
  return 1
}

# Copy the contents of <src> into <dst>, an existing empty directory, with
# ditto, then give <dst> the root's own mode and times (ditto leaves the
# destination root's as they were). Run vera_tree_prescan first: ditto
# blocks forever on a FIFO. Returns 1, with ditto's messages on stderr, when
# the copy did not finish cleanly; whatever was copied is left in place.
vera_tree_fill() {
  local src="${1:-}" dst="${2:-}"
  if [ ! -d "$src" ]; then
    error_msg "vera_tree_fill: not a directory: $src"
    return 1
  fi
  if [ ! -d "$dst" ] || [ -n "$(ls -A "$dst" 2>/dev/null)" ]; then
    error_msg "vera_tree_fill: destination is not an empty directory: $dst"
    return 1
  fi
  local errs rc
  errs=$(ditto "$src" "$dst" 2>&1 >/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    error_msg "ditto exited $rc copying $src to $dst"
    [ -n "$errs" ] && printf '%s\n' "$errs" | sed 's/^/  /' >&2
    return 1
  fi
  chmod "$(stat -f '%Mp%Lp' "$src")" "$dst" 2>/dev/null
  touch -r "$src" "$dst" || return 1
  return 0
}

# Check that <dst> holds a faithful copy of <src>:
#
#   vera_tree_verify [--checksum] [--work <dir>] <src> <dst>
#
# Every source path is looked up on the copy (never by comparing name
# bytes: HFS+ stores names NFD), and compared for type, permission bits,
# BSD flags, whole-second mtime (files and directories), size (files),
# link target (symlinks), hard-link grouping, extended attribute names and
# sizes, and explicit ACL entries. Directory sizes, link counts, symlink
# modes and mtimes, owners, and xattrs the copy has beyond the source's are
# not compared. --checksum adds a content compare of every regular file.
#
# Prints one line per finding: missing, extra, type, mode, flags, mtime,
# size, target, hardlink, xattr, acl, content, or not-carried (setuid,
# setgid, sticky, inherited acl). Returns 0 when the only findings are not-carried,
# 1 when anything else was found, 2 on a usage or I/O error.
#
# The work files hold the tree's names. --work puts them somewhere other
# than $TMPDIR (inside the encrypted volume, when the source is itself a
# container); the directory is created and removed.
vera_tree_verify() {
  local checksum=false work=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --checksum) checksum=true; shift ;;
      --work) work="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
      *) break ;;
    esac
  done
  local src="${1:-}" dst="${2:-}"
  if [ ! -d "$src" ] || [ ! -d "$dst" ]; then
    error_msg "vera_tree_verify: usage: vera_tree_verify [--checksum] [--work <dir>] <src> <dst>"
    return 2
  fi
  if [ -n "$work" ]; then
    mkdir -p "$work" || return 2
    work=$(mktemp -d "$work/verify.XXXXXX") || return 2
  else
    work=$(mktemp -d "${TMPDIR:-/tmp}/vera_verify.XXXXXX") || return 2
  fi
  local rc
  _vera_tree_verify_in "$checksum" "$src" "$dst" "$work"
  rc=$?
  rm -rf "$work"
  return "$rc"
}

_vera_tree_verify_in() {
  local checksum="$1" src="$2" dst="$3" w="$4"
  local rel show
  # Source walk: what is missing on the copy is reported here; the rest go
  # into aligned NUL lists (source path, copy path) plus a display list.
  # Each output file is opened once for the whole loop.
  (cd "$src" && find . -print0) > "$w/s.rel" || return 2
  while IFS= read -r -d '' rel; do
    show=${rel//$'\n'/?}
    if [ ! -e "$dst/$rel" ] && [ ! -L "$dst/$rel" ]; then
      printf 'missing\t%s\n' "$show"
      continue
    fi
    printf '%s\0' "$src/$rel" >&3
    printf '%s\0' "$dst/$rel" >&4
    printf '%s\n' "$show" >&5
    if [ ! -L "$src/$rel" ]; then
      printf '%s\0' "$src/$rel" >&6
      printf '%s\0' "$dst/$rel" >&7
      if [ -f "$src/$rel" ]; then
        printf '%s\0' "$src/$rel" >&8
        printf '%s\0' "$dst/$rel" >&9
        printf '%s\n' "$show" >&10
      fi
    fi
  done < "$w/s.rel" > "$w/report" 3> "$w/s.paths" 4> "$w/d.paths" 5> "$w/names" \
    6> "$w/s.ls" 7> "$w/d.ls" 8> "$w/s.files" 9> "$w/d.files" 10> "$w/f.names"
  # Copy walk: anything the source does not have (APFS lookups are
  # normalization-insensitive too, so an NFD name finds its NFC source).
  (cd "$dst" && find . -print0) > "$w/d.rel" || return 2
  while IFS= read -r -d '' rel; do
    if [ ! -e "$src/$rel" ] && [ ! -L "$src/$rel" ]; then
      printf 'extra\t%s\n' "${rel//$'\n'/?}" >> "$w/report"
    fi
  done < "$w/d.rel"

  # stat both sides in the same order. %p octal type+mode, %z size, %m
  # mtime, %i inode, %f flags, %Y link target (last: it may hold spaces).
  local fmt='%p%t%z%t%m%t%i%t%f%t%Y'
  local n
  n=$(wc -l < "$w/names" | tr -d ' ')
  if [ "$n" -gt 0 ]; then
    xargs -0 stat -f "$fmt" < "$w/s.paths" > "$w/s.stat" 2>/dev/null
    xargs -0 stat -f "$fmt" < "$w/d.paths" > "$w/d.stat" 2>/dev/null
    if [ "$(wc -l < "$w/s.stat" | tr -d ' ')" != "$n" ] ||
       [ "$(wc -l < "$w/d.stat" | tr -d ' ')" != "$n" ]; then
      error_msg "vera_tree_verify: could not stat every entry (changed during the verify?)"
      return 2
    fi
    paste "$w/s.stat" "$w/d.stat" "$w/names" | awk -F'\t' '
      function oct(s,   i, v) { v = 0; for (i = 1; i <= length(s); i++) v = v * 8 + substr(s, i, 1); return v }
      { sp = oct($1); dp = oct($7)
        st = int(sp / 4096); dt = int(dp / 4096)
        name = $13; for (i = 14; i <= NF; i++) name = name "\t" $i
        if (st != dt) { print "type\t" name; next }
        islink = (st == 10); isfile = (st == 8); isroot = (name == ".")
        if (!islink) {
          # rwx bits must match; setuid (04000), setgid (02000) and sticky
          # (01000) the copy lacks are not carried, ones it gained are a
          # mismatch.
          sm = sp % 4096; dm = dp % 4096
          if (sm % 512 != dm % 512) printf "mode\t%s\t%o -> %o\n", name, sm, dm
          sh = int(sm / 512); dh = int(dm / 512)
          if (sh % 2 == 1 && dh % 2 == 0)                 print "not-carried\t" name "\tsticky"
          if (int(sh / 2) % 2 == 1 && int(dh / 2) % 2 == 0) print "not-carried\t" name "\tsetgid"
          if (sh >= 4 && dh < 4)                          print "not-carried\t" name "\tsetuid"
          if ((dh % 2 == 1 && sh % 2 == 0) || (int(dh / 2) % 2 == 1 && int(sh / 2) % 2 == 0) || (dh >= 4 && sh < 4))
            printf "mode\t%s\t%o -> %o\n", name, sm, dm
          if ($5 != $11) print "flags\t" name "\t" $5 " -> " $11
          if ($3 != $9) print "mtime\t" name "\t" $3 " -> " $9
        }
        if (isfile && $2 != $8) print "size\t" name "\t" $2 " -> " $8
        if (islink && $6 != $12) print "target\t" name
        if (isfile) {
          if (($4 in s2d) && s2d[$4] != $10) print "hardlink\t" name
          else if (($10 in d2s) && d2s[$10] != $4) print "hardlink\t" name
          s2d[$4] = $10; d2s[$10] = $4
        }
      }' >> "$w/report"
  fi

  # xattrs and ACLs, from ls -lne@ on files and directories. ls sorts its
  # operands, so entries are keyed by name with the side's prefix removed.
  if [ -s "$w/s.ls" ]; then
    {
      xargs -0 env LC_ALL=C ls -ldne@ < "$w/s.ls" 2>/dev/null | sed 's/^/S/'
      xargs -0 env LC_ALL=C ls -ldne@ < "$w/d.ls" 2>/dev/null | sed 's/^/D/'
    } | awk -v sp="$src/" -v dp="$dst/" '
      function key(line, side,   p) {
        sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "", line)
        p = (side == "S") ? sp : dp
        if (index(line, p) == 1) line = substr(line, length(p) + 1)
        return line
      }
      { side = substr($0, 1, 1); line = substr($0, 2) }
      line ~ /^\t/ {                      # xattr: <tab>name<tab>  size
        split(line, a, "\t"); sz = a[3]; gsub(/ /, "", sz)
        x[side, cur[side], a[2]] = sz
        if (side == "S") xs[cur["S"], a[2]] = 1
        next }
      line ~ /^ [0-9]+: / {               # ACL entry
        e = line; sub(/^ [0-9]+: /, "", e)
        if (e ~ / inherited /) { if (side == "S") inh[cur["S"]] = 1; next }
        acl[side, cur[side]] = acl[side, cur[side]] "|" e
        seen[cur[side]] = 1
        next }
      { cur[side] = key(line, side); seen[cur[side]] = 1 }
      END {
        for (k in xs) {
          split(k, b, SUBSEP)
          if (!(("D", b[1], b[2]) in x)) print "xattr\t" b[1] "\t" b[2] " missing"
          else if (x["S", b[1], b[2]] != x["D", b[1], b[2]]) print "xattr\t" b[1] "\t" b[2] " size"
        }
        for (k in seen) if (acl["S", k] != acl["D", k]) print "acl\t" k
        for (k in inh) print "not-carried\t" k "\tinherited acl"
      }' >> "$w/report"
  fi

  # Content: one shasum pass per side, aligned by order. shasum escapes a
  # name holding a newline or backslash with a leading backslash.
  if [ "$checksum" = true ] && [ -s "$w/s.files" ]; then
    xargs -0 shasum -a 256 < "$w/s.files" 2>/dev/null | awk '{ h = $1; sub(/^\\/, "", h); print h }' > "$w/s.sum"
    xargs -0 shasum -a 256 < "$w/d.files" 2>/dev/null | awk '{ h = $1; sub(/^\\/, "", h); print h }' > "$w/d.sum"
    n=$(wc -l < "$w/f.names" | tr -d ' ')
    if [ "$(wc -l < "$w/s.sum" | tr -d ' ')" != "$n" ] ||
       [ "$(wc -l < "$w/d.sum" | tr -d ' ')" != "$n" ]; then
      error_msg "vera_tree_verify: could not read every file for the content compare"
      return 2
    fi
    paste "$w/s.sum" "$w/d.sum" "$w/f.names" | awk -F'\t' '$1 != $2 { print "content\t" $3 }' >> "$w/report"
  fi

  [ -s "$w/report" ] || return 0
  sort -t "$(printf '\t')" -k2,2 -k1,1 "$w/report"
  awk -F'\t' '$1 != "not-carried" { f = 1 } END { exit !f }' "$w/report" && return 1
  return 0
}
