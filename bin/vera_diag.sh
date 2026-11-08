#!/usr/bin/env bash
#
# vera_diag.sh
#
# Diagnostic tool for the vera-* family. Inspects vera-sync's recorded
# state (cached canonical tuples) against on-disk reality (Unison
# archive files on each side). Replaces the lost signal from the
# archive-presence gate rollback with an on-demand surface.
#
# Read-only: never invokes unison or vera-sync; never writes state.
#
# See docs/spec.md "Cached canonical tuple" + "Unison archive-dir
# resolution" for the underlying mechanics this tool surfaces.
#

usage_main() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [-h|--help|--version] <subcommand> [args...]

Subcommands:
  sync   Inspect vera-sync's cached tuple and on-disk archive files,
         per container, on local and (optionally) remote sides.

Run '${VERA_PROG:-$0} <subcommand> --help' for subcommand-specific usage.
EOF
}

usage_sync() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} sync [-r <host>] [<container>...]
       ${VERA_PROG:-$0} sync --all [-r <host>]

Inspect cached canonical tuple + on-disk Unison archives for one or
more containers. Read-only.

Options:
  -r <host>   Also probe the remote side via SSH.
  --all       Iterate every container with a cached tuple under
              ~/.vera-sync/last-sync.*.
  -h --help   Print this message.

Examples:
  ${VERA_PROG:-$0} sync                            # all locally-mounted containers, local only
  ${VERA_PROG:-$0} sync personal                   # single container, local only
  ${VERA_PROG:-$0} sync -r myserver personal       # local + remote
  ${VERA_PROG:-$0} sync --all -r myserver          # every cached repo, both sides
EOF
}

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

# Source libaries here
source_library "common.sh" || exit 1

VERSION="v2.1.1"

# List ar* files in a unison-dir as "<name>\t<bytes>\t<ISO-mtime>" lines.
# Local form. Empty output if dir missing or no archives.
list_archives_local() {
  local unison_dir="$1"
  [ -d "$unison_dir" ] || return 0
  for f in "$unison_dir"/ar*; do
    [ -f "$f" ] || continue
    local bytes mtime name
    name=$(basename "$f")
    bytes=$(stat -f '%z' "$f" 2>/dev/null || stat -c '%s' "$f" 2>/dev/null)
    mtime=$(stat -f '%Sm' -t '%Y-%m-%dT%H:%M:%SZ' "$f" 2>/dev/null \
            || date -u -r "$(stat -c '%Y' "$f" 2>/dev/null)" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)
    printf '%s\t%s\t%s\n' "$name" "$bytes" "$mtime"
  done
}

# Remote variant via SSH. Same output format.
#
# $unison_dir is whatever find_unison_dir resolved on the peer, which
# on that side can be $UNISON -- operator-controlled, not an internal literal.
# It is joined into a string the peer's shell parses, so it goes through
# shell_quote for the same reason check_vc_symlink_remote's name does.
list_archives_remote() {
  local host="$1"
  local unison_dir="$2"
  ssh -o BatchMode=yes "$host" "
    unison_dir=$(shell_quote "$unison_dir")
    [ -d \"\$unison_dir\" ] || exit 0
    for f in \"\$unison_dir\"/ar*; do
      [ -f \"\$f\" ] || continue
      name=\$(basename \"\$f\")
      bytes=\$(stat -f '%z' \"\$f\" 2>/dev/null || stat -c '%s' \"\$f\" 2>/dev/null)
      mtime=\$(stat -f '%Sm' -t '%Y-%m-%dT%H:%M:%SZ' \"\$f\" 2>/dev/null \
              || date -u -r \"\$(stat -c '%Y' \"\$f\" 2>/dev/null)\" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)
      printf '%s\t%s\t%s\n' \"\$name\" \"\$bytes\" \"\$mtime\"
    done
  "
}

# Format bytes as "<n> MB" (1 decimal) for sizes >= 1 MB; "<n> KB" below that.
human_size() {
  local b="$1"
  if [ -z "$b" ] || [ "$b" -lt 1024 ] 2>/dev/null; then
    printf '%s B' "${b:-?}"
  elif [ "$b" -lt 1048576 ] 2>/dev/null; then
    awk -v b="$b" 'BEGIN { printf "%.1f KB", b/1024 }'
  else
    awk -v b="$b" 'BEGIN { printf "%.1f MB", b/1048576 }'
  fi
}

# Echo the short prefix of an archive name for findings (8 hex chars after 'ar').
short_archive() {
  local name="$1"
  printf '%s...' "$(printf '%s' "$name" | cut -c1-10)"
}

# Print one container's diagnostic block. Args: name, remote_host (empty
# for local-only). Reads cache via get_cached_field; resolves unison-dirs
# via find_unison_dir; flags drift in the findings column.
print_container_diag() {
  local name="$1"
  local host="$2"
  local cache_file
  cache_file=$(vera_sync_cache_file "$name")

  echo "== $name =="
  echo

  echo "Cached tuple ($cache_file):"
  if [ ! -f "$cache_file" ]; then
    echo "  (no cached tuple -- container has not yet been synced by vera-sync)"
    echo
    return 0
  fi
  local cached_local_root cached_remote_spec cached_unison_ver
  local cached_local_hash cached_remote_hash cached_ts
  cached_local_root=$(get_cached_field "$name" "canonical_local_root")
  cached_remote_spec=$(get_cached_field "$name" "canonical_remote_spec")
  cached_unison_ver=$(get_cached_field "$name" "unison_version")
  cached_local_hash=$(get_cached_field "$name" "local_archive_hash")
  cached_remote_hash=$(get_cached_field "$name" "remote_archive_hash")
  cached_ts=$(get_cached_field "$name" "last_success_timestamp")
  printf '  %-24s %s\n' "canonical_local_root"    "$cached_local_root"
  printf '  %-24s %s\n' "canonical_remote_spec"   "$cached_remote_spec"
  printf '  %-24s %s\n' "profile_name"            "vera-sync"
  printf '  %-24s %s\n' "unison_version"          "$cached_unison_ver"
  printf '  %-24s %s\n' "local_archive_hash"      "${cached_local_hash:-<empty>}"
  printf '  %-24s %s\n' "remote_archive_hash"     "${cached_remote_hash:-<empty>}"
  printf '  %-24s %s\n' "last_success_timestamp"  "$cached_ts"
  echo

  local local_unison_dir local_archives
  local_unison_dir=$(find_unison_dir)
  echo "Local archives:"
  printf '  %-24s %s\n' "unison-dir" "$local_unison_dir"
  local_archives=$(list_archives_local "$local_unison_dir")
  local local_arX_present="" local_arX_paired_size="" local_arX_paired_mtime=""
  if [ -z "$local_archives" ]; then
    echo "  (no ar* files found)"
  else
    while IFS=$'\t' read -r arname bytes mtime; do
      local tag=""
      if [ -n "$cached_local_hash" ] && [ "$arname" = "ar$cached_local_hash" ]; then
        tag="[matches cached local_archive_hash]"
        local_arX_present="$arname"
        local_arX_paired_size="$bytes"
        local_arX_paired_mtime="$mtime"
      fi
      printf '  %-24s %-12s %-22s %s\n' "$arname" "$(human_size "$bytes")" "$mtime" "$tag"
    done <<< "$local_archives"
  fi
  echo

  local remote_unison_dir="" remote_archives=""
  if [ -n "$host" ]; then
    remote_unison_dir=$(find_unison_dir "$host")
    echo "Remote archives (ssh $host):"
    if [ -z "$remote_unison_dir" ]; then
      echo "  (ssh to $host failed -- cannot resolve remote unison-dir)"
      echo
      host=""
    else
      printf '  %-24s %s\n' "unison-dir" "$remote_unison_dir"
      remote_archives=$(list_archives_remote "$host" "$remote_unison_dir")
      if [ -z "$remote_archives" ]; then
        echo "  (no ar* files found)"
      else
        while IFS=$'\t' read -r arname bytes mtime; do
          local tag=""
          if [ -n "$cached_remote_hash" ] && [ "$arname" = "ar$cached_remote_hash" ]; then
            tag="[matches cached remote_archive_hash]"
          elif [ -n "$local_arX_paired_size" ] \
               && [ "$bytes" != "$local_arX_paired_size" ] 2>/dev/null \
               && [ "$mtime" = "$local_arX_paired_mtime" ]; then
            tag="[paired with local $(short_archive "$local_arX_present"); expected cached remote_archive_hash]"
          fi
          printf '  %-24s %-12s %-22s %s\n' "$arname" "$(human_size "$bytes")" "$mtime" "$tag"
        done <<< "$remote_archives"
      fi
      echo
    fi
  fi

  echo "Findings:"
  local any_finding=false
  if [ -n "$cached_local_hash" ] && [ -z "$local_arX_present" ]; then
    echo "  - cached local_archive_hash is '$cached_local_hash' but no ar$cached_local_hash file exists locally."
    any_finding=true
  fi
  if [ -z "$cached_local_hash" ] && [ -n "$local_archives" ]; then
    echo "  - cached local_archive_hash is empty but local ar* archives exist; log gap from a prior capture."
    any_finding=true
  fi
  if [ -n "$host" ] && [ -z "$cached_remote_hash" ] && [ -n "$remote_archives" ]; then
    echo "  - cached remote_archive_hash is empty but the remote has ar* archives; log gap from a prior capture (possibly a unison-dir asymmetry; rerun vera-sync once to repopulate)."
    any_finding=true
  fi
  if [ -n "$host" ] && [ -n "$cached_remote_hash" ] && [ -n "$remote_archives" ]; then
    if ! grep -qF "ar$cached_remote_hash" <<< "$remote_archives"; then
      echo "  - cached remote_archive_hash is '$cached_remote_hash' but no ar$cached_remote_hash file exists on $host."
      any_finding=true
    fi
  fi
  if [ -n "$host" ] && [ -n "$remote_unison_dir" ] && [ "$remote_unison_dir" != "$local_unison_dir" ]; then
    echo "  - local and remote unison-dirs differ ('$local_unison_dir' vs '$remote_unison_dir'). This is expected on mixed setups; vera-sync no longer enforces symmetry."
    any_finding=true
  fi
  if [ "$any_finding" = false ]; then
    echo "  (none -- cache and on-disk state are consistent)"
  fi
  echo
}

# Discover containers from veracrypt --text --list. Output one name per
# line. Empty if veracrypt is absent or nothing mounted.
discover_local_containers() {
  command -v veracrypt >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -lt 4 ] && continue
    basename "$4"
  done < <(veracrypt --text --list 2>/dev/null)
}

# Iterate every ~/.vera-sync/last-sync.* and emit the container name.
discover_cached_containers() {
  local cache_dir="$HOME/.vera-sync"
  [ -d "$cache_dir" ] || return 0
  for f in "$cache_dir"/last-sync.*; do
    [ -f "$f" ] || continue
    basename "$f" | sed 's/^last-sync\.//'
  done
}

cmd_sync() {
  local host=""
  local all=false
  local names=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage_sync; exit 0 ;;
      -r) host="$2"; shift 2 ;;
      --all) all=true; shift ;;
      -*) echo "Error: unknown option '$1'" >&2; usage_sync >&2; exit 2 ;;
      *) names+=("$1"); shift ;;
    esac
  done

  if [ "$all" = true ] && [ ${#names[@]} -gt 0 ]; then
    echo "Error: --all is mutually exclusive with explicit container names." >&2
    exit 2
  fi

  if [ "$all" = true ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && names+=("$n")
    done < <(discover_cached_containers)
    if [ ${#names[@]} -eq 0 ]; then
      echo "No cached tuples found under ~/.vera-sync/. Nothing to diagnose."
      exit 0
    fi
  elif [ ${#names[@]} -eq 0 ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && names+=("$n")
    done < <(discover_local_containers)
    if [ ${#names[@]} -eq 0 ]; then
      echo "No containers discovered (veracrypt --text --list is empty or veracrypt absent)."
      echo "Pass explicit container names, or --all to iterate every cached tuple."
      exit 0
    fi
  fi

  for n in "${names[@]}"; do
    print_container_diag "$n" "$host"
  done
}

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }

case "${1:-}" in
  -h|--help|"") usage_main; exit 0 ;;
  sync) shift; cmd_sync "$@" ;;
  *) echo "Error: unknown subcommand '$1'" >&2; usage_main >&2; exit 2 ;;
esac
