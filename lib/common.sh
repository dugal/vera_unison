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

# resolve a non-interactive password source for create/mount, printed
# on stdout (captured by the caller into a variable -- never echoed to the
# terminal, never placed on a command line). Precedence:
#   1. --stdin  => read exactly one line from THIS process's stdin.
#   2. $VERA_PASSWORD (env fallback).
# When neither is active, prints nothing and the caller leaves veracrypt to
# prompt interactively (the default, unchanged behavior). The password is
# forwarded to veracrypt via its `--stdin` flag, so it stays out of `ps` and
# out of the `-D`/`-E` debug echo (which prints the command string only).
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

# Cached canonical tuple.
#
# After each successful sync of a directory, vera-sync records the canonical
# inputs and the observed archive hash(es) to ~/.vera-sync/last-sync.<dir>.
# The cache is diagnostic-only -- an observational log of "what hash did
# unison produce on the last successful sync?" -- not a gating signal. On
# the next invocation, the cached tuple drives canonicalization-diff messages
# (info-only; "X -> Y" when any canonical input has changed) and is read by
# `vera-diag sync` to compare cache against on-disk state on demand. Archive
# presence itself is unison's concern, not vera-sync's.
#
# archive_hash values come from `ls -t <unison_dir>/ar*` after the successful
# sync (via find_unison_dir per side), not from reimplementing unison's hash.

# Path to the cache file for a given dir. Honors XDG-ish layout under $HOME.
vera_sync_cache_file() {
  local dir_name="$1"
  echo "$HOME/.vera-sync/last-sync.$dir_name"
}

# Read a single field from a cached tuple. Empty on missing field/file.
get_cached_field() {
  local dir_name="$1"
  local field="$2"
  local cache_file
  cache_file=$(vera_sync_cache_file "$dir_name")
  [ -f "$cache_file" ] || return 0
  awk -F= -v key="$field" '$1 == key { sub(/^[^=]+=/, ""); print; exit }' "$cache_file"
}

# Write the cached tuple. local_archive_hash/remote_archive_hash may be empty
# (e.g., local SSD mode has no separate remote).
write_cached_tuple() {
  local dir_name="$1"
  local canonical_local="$2"
  local canonical_remote="$3"
  local unison_ver="$4"
  local local_hash="$5"
  local remote_hash="$6"
  local cache_dir="$HOME/.vera-sync"
  mkdir -p "$cache_dir" 2>/dev/null || return 1
  local cache_file
  cache_file=$(vera_sync_cache_file "$dir_name")
  {
    echo "canonical_local_root=$canonical_local"
    echo "canonical_remote_spec=$canonical_remote"
    echo "profile_name=vera-sync"
    echo "unison_version=$unison_ver"
    echo "local_archive_hash=$local_hash"
    echo "remote_archive_hash=$remote_hash"
    echo "last_success_timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$cache_file"
}

# 0 if cached canonical_local_root and canonical_remote_spec match the
# given values; 1 if any differ; 2 if no cached tuple. Used to decide
# whether the cached archive_hash is still meaningful for the
# archive-presence preflight.
cached_tuple_matches() {
  local dir_name="$1"
  local new_local="$2"
  local new_remote="$3"
  local cache_file
  cache_file=$(vera_sync_cache_file "$dir_name")
  [ -f "$cache_file" ] || return 2
  local old_local old_remote
  old_local=$(get_cached_field "$dir_name" "canonical_local_root")
  old_remote=$(get_cached_field "$dir_name" "canonical_remote_spec")
  [ "$old_local" = "$new_local" ] && [ "$old_remote" = "$new_remote" ]
}

# Echo each canonicalization change as a one-line info message. No-op if
# no cached tuple exists for the dir.
emit_canonicalization_diff() {
  local dir_name="$1"
  local new_local="$2"
  local new_remote="$3"
  local new_uver="$4"
  local cache_file
  cache_file=$(vera_sync_cache_file "$dir_name")
  [ -f "$cache_file" ] || return 0
  local last_ts old_local old_remote old_uver
  last_ts=$(get_cached_field "$dir_name" "last_success_timestamp")
  old_local=$(get_cached_field "$dir_name" "canonical_local_root")
  old_remote=$(get_cached_field "$dir_name" "canonical_remote_spec")
  old_uver=$(get_cached_field "$dir_name" "unison_version")
  if [ "$old_local" != "$new_local" ]; then
    info_msg "Canonicalized local '$dir_name': $old_local -> $new_local (changed since last sync $last_ts)"
  fi
  if [ "$old_remote" != "$new_remote" ]; then
    info_msg "Canonicalized remote '$dir_name': $old_remote -> $new_remote (changed since last sync $last_ts)"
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
# pair lives here", which is the only question the migration guard asks.
archive_count() {
  local dir="$1"
  [ -d "$dir" ] || { printf '0\n'; return 0; }
  ls "$dir"/ar* 2>/dev/null | wc -l | tr -d ' '
}

# Probe a peer's state for one container in a single round trip (the
# responder-side migration carry-forward): whether its state directory exists,
# how many ar* it holds, and how many ar* remain in its legacy unison
# directory. Prints `<exists:0|1> <state_ar_count> <legacy_ar_count>`; empty
# on ssh failure.
#
# Three facts in one connection because the responder-side guard needs all
# three and ssh latency dominates. The legacy cascade here deliberately does
# NOT consult the peer's $UNISON: under relocation the only thing that sets
# UNISON on the responder is our own -servercmd, so reading it back would
# report our dictation as if it were the peer's prior state.
remote_state_probe() {
  local host="$1"
  local dictated_expr
  dictated_expr=$(remote_state_dir_expr "$2")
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
    printf '%s %s %s\n' \"\$ex\" \"\$sc\" \"\$lc\"
  "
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

