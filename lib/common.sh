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
# `.worktrees` is included because git worktrees are per-machine throwaway
# state and must never sync between sides.
write_baseline_profile() {
  local profile_file="$1"
  cat > "$profile_file" <<'PROFILE'
# vera-sync managed profile (seeded once on first run; not modified afterward).
# You may add, remove, or change unison directives below; vera-sync will
# preserve any non-empty contents byte-for-byte.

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
PROFILE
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
# Output: single path on stdout. Empty on ssh failure for the remote form.
find_unison_dir() {
  local create=false host=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --create) create=true; shift ;;
      *) host="$1"; shift ;;
    esac
  done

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
capture_local_archive_hash() {
  local unison_dir
  unison_dir=$(find_unison_dir)
  local newest
  newest=$(ls -t "$unison_dir"/ar* 2>/dev/null | head -1)
  [ -n "$newest" ] || return 0
  basename "$newest" | sed 's/^ar//'
}

# Echo the remote archive hash of the most recently touched ar* file in
# the remote's unison archive-dir (resolved via find_unison_dir over ssh).
# Empty if none exists or SSH fails.
capture_remote_archive_hash() {
  local host="$1"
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

