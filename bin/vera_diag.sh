#!/usr/bin/env bash
#
# vera_diag.sh
#
# Diagnostic tool for the vera CLI. Inspects vera-sync's recorded
# state (cached canonical tuples) against on-disk reality (Unison
# archive files on each side). Replaces the lost signal from the
# archive-presence gate rollback with an on-demand surface.
#
# Read-only: never invokes unison or vera sync; never writes state.
#
# See docs/spec.md "Cached canonical tuple" + "Unison archive-dir
# resolution" for the underlying mechanics this tool surfaces.
#

usage_main() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [-h|--help|--version] <subcommand> [args...]

Subcommands:
  sync      Inspect vera sync's per-target sync records and on-disk archive files,
            per container, on local and (optionally) remote sides.
  profile   Report which baseline ignore patterns and preferences are
            absent from each vera-sync.prf, and print the lines to add.

Run '${VERA_PROG:-$0} <subcommand> --help' for subcommand-specific usage.
EOF
}

usage_profile() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} profile [-r] [<container>...]

Compare each vera-sync managed profile against the baseline this version
of vera sync would seed, and report which baseline ignore patterns and
which baseline preferences are absent, with the exact lines to add.

Read-only: never writes to a profile, never creates a directory, never
invokes unison or vera sync. Exits 0 whether or not drift is found -- this
is a diagnostic, not a gate, and nothing wires it into a sync preflight.

Why it exists: vera sync seeds a profile only when it is missing or empty
and then preserves it byte-for-byte, so it can never update its own
baseline on an install that already has a profile. Every baseline addition
inherits that gap. This command is how you find out.

Options:
  -r          Report only profiles with drift; stay silent on the rest.
  -h --help   Print this message.

Examples:
  ${VERA_PROG:-$0} profile                 # the seed template + every discovered container
  ${VERA_PROG:-$0} profile personal        # one container
  ${VERA_PROG:-$0} profile -r              # only what needs attention
EOF
}

usage_sync() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} sync [-r <host>] [<container>...]
       ${VERA_PROG:-$0} sync --all [-r <host>]

Inspect the sync record(s) + on-disk Unison archives for one or
more containers. Records live beside each side's unison state (the
container's state directory, or the state vault for a plain directory),
one per sync target; with -r the record for that peer is compared,
otherwise the most recent. Read-only. Ends with this node's residue outside the
unison directories in use: a dormant unison directory, stray
unison.log files, and what a container or plain -d directory removed by
hand left behind (a dangling link, an empty mount dir, archives in the
mounted state vault) -- 'vera clean' removes them.

Options:
  -r <host>   Also probe the remote side via SSH.
  --all       Iterate every name with a sync record in a mounted
              container or the state vault.
  -h --help   Print this message.

Examples:
  ${VERA_PROG:-$0} sync                            # all locally-mounted containers, local only
  ${VERA_PROG:-$0} sync personal                   # single container, local only
  ${VERA_PROG:-$0} sync -r myserver personal       # local + remote
  ${VERA_PROG:-$0} sync --all -r myserver          # every recorded name, both sides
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

VERSION="v3.5.0"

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
# for local-only). Reads the pair's sync record; resolves unison-dirs
# via find_unison_dir; flags drift in the findings column.
print_container_diag() {
  local name="$1"
  local host="$2"
  echo "== $name =="
  echo

  # The state directory is per container when relocation is
  # in effect, so the dir reported here is resolved by the same rule vera-sync
  # acts on (container_state_relocated) rather than from the global cascade,
  # which would name the wrong directory. Since `vera mount` creates the state
  # directory for every container, existence alone is not "relocated" -- an
  # archive inside it is. This is Stage C's evidence, so it must mean what
  # the sync does.
  local local_unison_dir local_archives
  local state_dir="" relocated=false legacy_dir crc=0
  legacy_dir=$(find_unison_dir)
  # The same root-kind test vera sync uses -- the symlink must
  # resolve into a mounted container of this name. A `-d` symlink into a
  # plain tree, or a container not mounted here, is not a container side,
  # and reporting container placement for it would name a remedy that does
  # not apply.
  local is_container=false odd_link=false mounts=() mp
  while IFS= read -r mp; do
    [ -n "$mp" ] && mounts+=("$mp")
  done < <(local_vc_mount_points)
  if symlink_into_mount "$name" "$HOME" ${mounts+"${mounts[@]}"}; then
    is_container=true
    state_dir=$(container_state_dir "$name")
    container_state_relocated "$name" || crc=$?
    [ "$crc" -eq 0 ] && relocated=true
  elif is_container_symlink "$name"; then
    odd_link=true
  fi
  # A plain side is placed by the vault rule vera sync uses.
  local plain_where="" root
  if [ "$is_container" = false ]; then
    root=$(cd -P "$HOME/$name" 2>/dev/null && pwd -P) || root=""
    plain_where=$(plain_side_placement \
      "$(local_vault_status "$HOME" ${mounts+"${mounts[@]}"})" "$HOME" "$root")
  fi
  if [ "$relocated" = true ]; then
    local_unison_dir="$state_dir"
  elif [ "$plain_where" = vault ]; then
    local_unison_dir=$(vault_state_dir)
  else
    local_unison_dir="$legacy_dir"
  fi
  # Records are per target, beside this side's unison state, and
  # written only by the node that initiates (a node that only
  # responds never has one). With -r the record for that peer is the one
  # compared; without, the most recent. Placement does not depend on any of
  # it, so with no record only the comparisons are skipped.
  local record="" rf ts newest="" others=()
  if [ -n "$host" ]; then
    local curl
    curl=$(canonical_ssh_url "$host") \
      && record=$(sync_record_file "$local_unison_dir" "$name" "$curl/$name")
    [ -f "$record" ] || record=""
  fi
  while IFS= read -r rf; do
    [ -n "$rf" ] || continue
    ts=$(get_record_field "$rf" "last_success_timestamp")
    if [ -z "$host" ] && { [ -z "$record" ] || [[ "$ts" > "$newest" ]]; }; then
      [ -n "$record" ] && others+=("$record")
      record="$rf"; newest="$ts"
    elif [ "$rf" != "$record" ]; then
      others+=("$rf")
    fi
  done < <(sync_record_files "$local_unison_dir" "$name")

  local has_cache=true
  local cached_local_root="" cached_remote_spec="" cached_unison_ver=""
  local cached_local_hash="" cached_remote_hash="" cached_ts=""
  if [ -z "$record" ]; then
    has_cache=false
    if [ -n "$host" ]; then
      echo "Sync record: none for $host on this node -- normal on a node that only responds to syncs, or before this pair's first sync from here; cache comparisons skipped"
    else
      echo "Sync record: none on this node -- normal on a node that only responds to syncs; cache comparisons skipped"
    fi
  else
    cached_local_root=$(get_record_field "$record" "canonical_local_root")
    cached_remote_spec=$(get_record_field "$record" "canonical_remote_spec")
    cached_unison_ver=$(get_record_field "$record" "unison_version")
    cached_local_hash=$(get_record_field "$record" "local_archive_hash")
    cached_remote_hash=$(get_record_field "$record" "remote_archive_hash")
    cached_ts=$(get_record_field "$record" "last_success_timestamp")
    echo "Sync record ($record):"
    printf '  %-24s %s\n' "canonical_local_root"    "$cached_local_root"
    printf '  %-24s %s\n' "canonical_remote_spec"   "$cached_remote_spec"
    printf '  %-24s %s\n' "profile_name"            "vera-sync"
    printf '  %-24s %s\n' "unison_version"          "$cached_unison_ver"
    printf '  %-24s %s\n' "local_archive_hash"      "${cached_local_hash:-<empty>}"
    printf '  %-24s %s\n' "remote_archive_hash"     "${cached_remote_hash:-<empty>}"
    printf '  %-24s %s\n' "last_success_timestamp"  "$cached_ts"
  fi
  if [ ${#others[@]} -gt 0 ]; then
    echo "Other sync targets recorded for '$name':"
    for rf in "${others[@]}"; do
      printf '  %-48s %s\n' "$(get_record_field "$rf" "canonical_remote_spec")" \
        "$(get_record_field "$rf" "last_success_timestamp")"
    done
  fi
  echo

  echo "Local archives:"
  if [ "$is_container" = false ] && [ -n "$plain_where" ] && [ "$plain_where" != no-vault ]; then
    case "$plain_where" in
      vault)           printf '  %-24s %s\n' "placement" "vault (plain directory; state in this node's state vault)" ;;
      legacy)          printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- plain directory's state is still in plaintext; vera sync refuses it until 'vera clean' removes that state (the next sync starts fresh)" ;;
      no-state-dir)    printf '  %-24s %s\n' "placement" "none -- state vault not fully initialized (no state directory); vera sync refuses this plain directory until the vault is unmounted and remounted using vera mount" ;;
      vault-unmounted) printf '  %-24s %s\n' "placement" "unknown -- the state vault is not mounted; vera sync skips this plain directory" ;;
    esac
  elif [ "$relocated" = true ]; then
    printf '  %-24s %s\n' "placement" "relocated (in container, above the replica root)"
  else
    if [ "$is_container" = true ] && [ "$crc" -eq 2 ]; then
      printf '  %-24s %s\n' "placement" "none -- container $name not fully initialized (no state directory); vera sync refuses it until it is unmounted and remounted using vera mount"
    elif [ "$is_container" = true ]; then
      printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- its state is still in plaintext; vera sync refuses this container until 'vera clean' removes that state (the next sync starts fresh)"
    elif [ "$odd_link" = true ]; then
      printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- \$HOME/$name does not resolve into a mounted container here (not mounted, or a symlink into a plain directory); no state vault, so vera sync refuses it until 'vera create --vault'"
    else
      printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- plain directory, no state vault; vera sync refuses it until 'vera create --vault'"
    fi
  fi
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
  local remote_probe="" remote_relocated="" prc=0
  if [ -n "$host" ]; then
    # The peer's placement is decided per side, by the same rule
    # vera-sync applies (peer_state_relocated), not copied from this side.
    # And by the peer's own root kind, as vera sync decides it for a
    # `-d` name -- a container here may pair with a plain directory there.
    # An unreadable kind (older peer shell, failed ssh) falls back to the
    # previous rule: probe when this side is a container.
    #
    # A plain peer side (anything but a resolving symlink) is placed
    # by the vault rule, from the same one-round-trip probe vera sync uses.
    # diag does not fetch the peer's veracrypt list, so a resolving
    # $HOME/vera-state counts as a mounted vault here; vera sync also
    # requires the list to name it.
    local remote_kind="" probe_peer=false dprobe vk ve _reserved vl peer_where=""
    if dprobe=$(remote_d_peer_probe "$host" "$name"); then
      read -r remote_kind vk ve _reserved vl <<< "$dprobe"
    fi
    case "$remote_kind" in
      link) probe_peer=true ;;
      dangling) remote_relocated="plain-dangling" ;;
      dir|none)
        peer_where=$(peer_plain_placement "$vk" "$ve" 0 "$vl" "$([ "$vk" = link ] && echo true || echo false)")
        remote_relocated="plain-$remote_kind"
        [ "$peer_where" = no-vault ] || remote_relocated="vault-$peer_where" ;;
      *) [ "$is_container" = true ] && probe_peer=true ;;
    esac
    if [ "$probe_peer" = true ]; then
      remote_probe=$(remote_state_probe "$host" "$name")
      peer_state_relocated "$name" "$remote_probe" || prc=$?
      case "$prc" in
        0) remote_relocated=true ;;
        1) remote_relocated=false ;;
        4) remote_relocated=nostate ;;
        *) remote_relocated=unknown ;;
      esac
    fi
    if [ "$remote_relocated" = true ]; then
      remote_unison_dir=$(find_unison_dir "$host" --unison-expr "$(remote_state_dir_expr "$name")")
    elif [ "$remote_relocated" = vault-vault ]; then
      remote_unison_dir=$(find_unison_dir "$host" --unison-expr "$(remote_state_dir_expr "$VAULT_NAME")")
    else
      remote_unison_dir=$(find_unison_dir "$host")
    fi
    echo "Remote archives (ssh $host):"
    if [ -z "$remote_unison_dir" ]; then
      echo "  (ssh to $host failed -- cannot resolve remote unison-dir)"
      echo
      host=""
    else
      case "$remote_relocated" in
        true)    printf '  %-24s %s\n' "placement" "relocated (in container, above the replica root)" ;;
        false)   printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- its state on $host is still in plaintext; vera sync refuses this container until 'vera clean' runs on $host (the next sync starts fresh)" ;;
        nostate) printf '  %-24s %s\n' "placement" "none -- on $host, container $name not fully initialized (no state directory); vera sync refuses it until it is unmounted and remounted there using vera mount" ;;
        unknown) printf '  %-24s %s\n' "placement" "unknown (state probe unreadable; vera sync will skip this container)" ;;
        plain-dir) printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- plain directory on $host, not a container; no state vault there, so vera sync refuses this pair" ;;
        vault-vault)  printf '  %-24s %s\n' "placement" "vault (plain directory on $host; state in its state vault)" ;;
        vault-legacy) printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- plain directory's state on $host is still in plaintext; vera sync refuses this pair until 'vera clean' runs on $host (the next sync starts fresh)" ;;
        vault-no-state-dir) printf '  %-24s %s\n' "placement" "none -- on $host, state vault not fully initialized (no state directory); vera sync refuses this pair until it is unmounted and remounted there using vera mount" ;;
        vault-vault-unmounted) printf '  %-24s %s\n' "placement" "unknown -- $host's state vault is not mounted; vera sync skips this pair" ;;
        plain-none) printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- \$HOME/$name does not exist on $host; no state vault there, so vera sync refuses this pair" ;;
        plain-dangling) printf '  %-24s %s\n' "placement" "legacy (plaintext unison directory) -- \$HOME/$name on $host is a symlink that does not resolve (container not mounted there)" ;;
      esac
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
  # Per-side placement, reported rather than acted on: `vera diag
  # sync` is read-only, so it names the side vera-sync will refuse.
  if [ "$is_container" = true ] && [ "$relocated" = false ]; then
    if [ "$crc" -eq 2 ]; then
      echo "  - container $name not fully initialized on this node (no state directory), so vera sync refuses it. unmount and remount using vera mount"
    else
      echo "  - plaintext state on this node: its archive is still in '$legacy_dir', so vera sync refuses this container. Run 'vera clean' here; the next sync starts fresh."
    fi
    any_finding=true
  fi
  if [ -n "$host" ] && [ "$remote_relocated" = false ]; then
    echo "  - plaintext state on $host: its archive is still in $host's own unison directory, so vera sync refuses this container. Run 'vera clean' on $host; the next sync starts fresh."
    any_finding=true
  fi
  if [ -n "$host" ] && [ "$remote_relocated" = nostate ]; then
    echo "  - On $host, container $name not fully initialized (no state directory), so vera sync refuses it. unmount and remount using vera mount"
    any_finding=true
  fi
  if [ -n "$host" ] && [ "$remote_relocated" = unknown ]; then
    echo "  - could not read $host's unison state for this container; vera sync will skip it until the probe succeeds."
    any_finding=true
  fi
  if [ -n "$cached_local_hash" ] && [ -z "$local_arX_present" ]; then
    echo "  - cached local_archive_hash is '$cached_local_hash' but no ar$cached_local_hash file exists locally."
    any_finding=true
  fi
  # With no record, say whether this node has ever synced the
  # container at all -- no archive here, in its state directory or naming it
  # from the default one, means it has not, in either direction.
  if [ "$has_cache" = false ] && [ "$is_container" = true ] \
     && [ "$(archive_count "$state_dir")" -eq 0 ] \
     && ! legacy_archive_names_container "$name"; then
    echo "  - never synced on this node: no archive here names this container. Its first sync uses the state directory."
    any_finding=true
  fi
  if [ "$has_cache" = true ] && [ -z "$cached_local_hash" ] && [ -n "$local_archives" ]; then
    echo "  - cached local_archive_hash is empty but local ar* archives exist; log gap from a prior capture."
    any_finding=true
  fi
  if [ "$has_cache" = true ] && [ -n "$host" ] && [ -z "$cached_remote_hash" ] && [ -n "$remote_archives" ]; then
    echo "  - cached remote_archive_hash is empty but the remote has ar* archives; log gap from a prior capture (possibly an earlier local/remote unison-dir asymmetry; run vera sync once to repopulate)."
    any_finding=true
  fi
  if [ -n "$host" ] && [ -n "$cached_remote_hash" ] && [ -n "$remote_archives" ]; then
    if ! grep -qF "ar$cached_remote_hash" <<< "$remote_archives"; then
      echo "  - cached remote_archive_hash is '$cached_remote_hash' but no ar$cached_remote_hash file exists on $host."
      any_finding=true
    fi
  fi
  if [ -n "$host" ] && [ -n "$remote_unison_dir" ] && [ "$remote_unison_dir" != "$local_unison_dir" ]; then
    echo "  - local and remote unison-dirs differ ('$local_unison_dir' vs '$remote_unison_dir'). This is expected on mixed setups; vera sync does not enforce symmetry."
    any_finding=true
  fi
  if [ "$any_finding" = false ]; then
    if [ "$has_cache" = true ]; then
      echo "  (none -- cache and on-disk state are consistent)"
    else
      echo "  (none -- no sync record on this node to compare against)"
    fi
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
    # The state vault is not a repo; it is reported on its own.
    is_vault_name "$(basename "$4")" && continue
    basename "$4"
  done < <(veracrypt --text --list 2>/dev/null)
}

# The containers `diag sync` reports on -- mount points under $HOME
# only, as `vera sync` filters its local side, each name once in listing
# order. A container also mounted from an SSD is one diag subject: every
# section reads $HOME/<name>, and an SSD pair's archives sit under the
# home-side placement, so the SSD mount would only repeat it.
discover_home_containers() {
  command -v veracrypt >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -lt 4 ] && continue
    case "$4" in "$HOME"/*) ;; *) continue ;; esac
    is_vault_name "$(basename "$4")" && continue
    basename "$4"
  done < <(veracrypt --text --list 2>/dev/null) | awk '!seen[$0]++'
}

# Every local veracrypt mount point (last field of a listing line), one per
# line; symlink_into_mount takes these.
local_vc_mount_points() {
  command -v veracrypt >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -lt 4 ] && continue
    printf '%s\n' "$4"
  done < <(veracrypt --text --list 2>/dev/null)
}

# Every name with a sync record on this node: each container mounted
# under $HOME, from its own state directory, plus every plain (-d) name
# recorded in the state vault. Records of an unmounted container are
# unreadable by construction, so it is not listed.
discover_cached_containers() {
  local n
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    [ -n "$(sync_record_files "$(container_state_dir "$n")" "$n")" ] && printf '%s\n' "$n"
  done < <(discover_home_containers)
  sync_record_names "$(vault_state_dir)"
}

# ---------------------------------------------------------------------------
# `profile` subcommand -- baseline drift reporter.
#
# ensure_unison_profile seeds a profile only when it is missing or empty and
# preserves any non-empty profile byte-for-byte. So vera-sync
# structurally cannot update its own baseline on an install that already has
# a profile, and EVERY baseline addition inherits that delivery gap -- the baseline's
# `.worktrees` already did. This subcommand makes the drift discoverable.
# Making it deliverable is future work; the two are complementary.
#
# Read-only on purpose. The mutating alternatives were both rejected: an
# install-time overwrite violates the byte-for-byte promise and cannot reach
# profiles inside unmounted containers, and a sync-time reconcile makes every
# sync a writer of a file the operator is told to edit and unison itself
# appends to via the `I`-key.
# ---------------------------------------------------------------------------

# Normalize a profile stream to one `key=value` line per assignment.
#
# Comparison cannot be byte-exact: the reference deployment's profile has its
# first 14 lines space-padded to exactly 132 columns by some external rewrite
# while the hand-added lines below are natural length. Normalizing surrounding
# whitespace is also what unison itself does to values.
#
# The one equivalence applied beyond whitespace is stripping a comma-free
# `{...}` wrapper, because a single-element alternation is measured identical
# to the bare form (`Name {.venv*}` == `Name .venv*`). That is a measured
# identity, NOT subsumption reasoning -- this deliberately does not try to
# decide whether a hand-written `Name {.venv,.venv2}` covers the baseline's
# `Name .venv*`. A false "missing" is a message the operator can see and
# dismiss; a false "present" would hide a real leak, so the bias is one-way.
normalize_profile_stream() {
  awk '
    {
      sub(/\r$/, "")
      line = $0
      gsub(/^[ \t]+/, "", line)
      gsub(/[ \t]+$/, "", line)
      if (line == "" || line ~ /^#/) next
      eq = index(line, "=")
      if (eq == 0) next
      key = substr(line, 1, eq - 1)
      val = substr(line, eq + 1)
      gsub(/^[ \t]+/, "", key); gsub(/[ \t]+$/, "", key)
      gsub(/^[ \t]+/, "", val); gsub(/[ \t]+$/, "", val)
      gsub(/[ \t]+/, " ", val)
      n = split(val, parts, " ")
      if (n > 0 && parts[n] ~ /^\{[^,{}]*\}$/) {
        parts[n] = substr(parts[n], 2, length(parts[n]) - 2)
        val = parts[1]
        for (i = 2; i <= n; i++) val = val " " parts[i]
      }
      print tolower(key) "=" val
    }
  '
}

# Echo the effective (last-assignment-wins) value of a scalar pref in a
# normalized stream. Echoes nothing when the key is never assigned.
#
# Prefs need the LAST assignment rather than set membership, because unison
# resolves scalar preferences last-assignment-wins. Treating them as a set
# would report `log = false` as present on a profile whose later `log = true`
# actually wins -- exactly the false "present" this command must not produce.
# `ignore` directives are the opposite: they accumulate and are
# order-independent (measured), so for those set membership IS the semantics.
effective_pref_value() {
  local normalized="$1"
  local key="$2"
  awk -v k="$key" '
    { i = index($0, "="); if (substr($0, 1, i - 1) == k) { v = substr($0, i + 1); seen = 1 } }
    END { if (seen) print v }
  ' <<< "$normalized"
}

# Report one profile: writes the human-readable report to stdout and returns
# 0 when the profile carries the full baseline, 1 when anything is absent.
# The caller captures stdout and decides whether to print it (-r).
#
# $1 = profile path, $2 = label for the heading.
report_one_profile() {
  local profile_file="$1"
  local label="$2"
  local normalized missing_ignores=() missing_prefs=()

  normalized=$(normalize_profile_stream < "$profile_file")

  # ignore directives: set membership, order-independent.
  local baseline_line norm_line
  while IFS= read -r baseline_line; do
    [ -n "$baseline_line" ] || continue
    norm_line=$(normalize_profile_stream <<< "$baseline_line")
    if ! grep -qxF -- "$norm_line" <<< "$normalized"; then
      missing_ignores+=("$baseline_line")
    fi
  done < <(baseline_ignores)

  # scalar prefs: effective value must match, not merely appear.
  local key want have
  while IFS= read -r baseline_line; do
    [ -n "$baseline_line" ] || continue
    norm_line=$(normalize_profile_stream <<< "$baseline_line")
    key="${norm_line%%=*}"
    want="${norm_line#*=}"
    have=$(effective_pref_value "$normalized" "$key")
    if [ "$have" != "$want" ]; then
      missing_prefs+=("$baseline_line")
    fi
  done < <(baseline_prefs)

  echo "$label"
  echo "  $profile_file"
  if [ ${#missing_prefs[@]} -eq 0 ] && [ ${#missing_ignores[@]} -eq 0 ]; then
    echo "  carries the full current baseline."
    return 0
  fi

  if [ ${#missing_prefs[@]} -gt 0 ]; then
    echo "  Baseline preferences absent or overridden (${#missing_prefs[@]}):"
    printf '    %s\n' "${missing_prefs[@]}"
  fi
  if [ ${#missing_ignores[@]} -gt 0 ]; then
    echo "  Baseline ignore patterns absent (${#missing_ignores[@]}):"
    printf '    %s\n' "${missing_ignores[@]}"
  fi
  echo "  Add the lines above to this profile by hand -- vera sync will not"
  echo "  rewrite a profile it did not seed."
  return 1
}

# container_profile_path, container_state_dir and is_container_symlink live in
# lib/common.sh: the derivation is shared with sync_volumes.sh, which
# resolves the same state directory to relocate unison's archives into it. The
# symlink gate is load-bearing in both -- see the comments there.

# Names that are definitely containers: currently mounted, or present as a
# container file in $HOME/volume. Used to tell a container apart from a `-d`
# additional directory, which must not be given a derived profile path.
#
# Deciding this from the symlink alone would be wrong in both directions: a
# mounted container whose symlink is missing would be called an additional
# directory, and the distinction is what keeps the plaintext ~/.unison from
# being attributed to a container.
container_name_set() {
  {
    discover_local_containers
    # Basename FIRST, then strip the extension -- the same order
    # mount_veracrypt.sh uses. Reversing it strips at the last dot anywhere
    # in the path, so any dot in a parent directory name mangles the result.
    local f base
    for f in "$HOME"/volume/*; do
      [ -f "$f" ] || continue
      base=$(basename "$f")
      echo "${base%.*}"
    done
  } | sed '/^$/d' | sort -u
}

# Enumerate every name worth reporting on: the containers above plus anything
# with a sync record (which picks up `-d` additional directories). The union
# matters because an unmounted container must be named as unreadable rather
# than omitted -- silence would read as a clean bill of health.
discover_profile_containers() {
  {
    container_name_set
    discover_cached_containers
  } | sed '/^$/d' | sort -u
}

cmd_profile() {
  local only_drift=false
  local names=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage_profile; exit 0 ;;
      -r) only_drift=true; shift ;;
      -*) echo "Error: unknown option '$1'" >&2; usage_profile >&2; exit 2 ;;
      *) names+=("$1"); shift ;;
    esac
  done

  if [ ${#names[@]} -eq 0 ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && names+=("$n")
    done < <(discover_profile_containers)
  fi

  local drift_count=0
  local report drifted

  # The global profile. Under option B this is demoted to a seed template --
  # it is what a container's profile is seeded FROM when non-empty -- so a
  # stale baseline here propagates into every container seeded afterward.
  # Resolved without --create: this command must not bring a directory into
  # existence as a side effect of being run.
  local global_dir global_profile
  global_dir=$(find_unison_dir)
  global_profile="$global_dir/vera-sync.prf"
  if [ -f "$global_profile" ] && [ -s "$global_profile" ]; then
    drifted=false
    report=$(report_one_profile "$global_profile" \
      "Seed template (global; seeds each container's profile when non-empty)") \
      || drifted=true
    [ "$drifted" = true ] && drift_count=$((drift_count + 1))
    if [ "$drifted" = true ] || [ "$only_drift" = false ]; then
      printf '%s\n\n' "$report"
    fi
  else
    printf 'Seed template (global)\n  %s\n  not seeded yet -- vera sync will write the current baseline on its next run.\n\n' \
      "$global_profile"
  fi

  if [ ${#names[@]} -eq 0 ]; then
    echo "No containers discovered (none mounted, none cached, none in \$HOME/volume)."
    echo "Pass container names explicitly to inspect their profiles."
    exit 0
  fi

  local known_containers
  known_containers=$(container_name_set)

  local n p
  for n in "${names[@]}"; do
    p=$(container_profile_path "$n")
    # Not the project's symlink layout, so it has no in-container state
    # directory to hold a profile. Say that, rather than deriving a path that
    # would resolve back to the plaintext global directory.
    if ! is_container_symlink "$n"; then
      if grep -qxF -- "$n" <<< "$known_containers"; then
        printf "Container '%s'\n  UNREADABLE -- '%s' is not a mount symlink, so this container has no\n  reachable state directory. Mount it and re-run; this is not a clean result.\n\n" \
          "$n" "$HOME/$n"
      else
        printf "Additional directory '%s'\n  no in-container profile -- '%s' is not a container mount symlink, so it has\n  no encrypted state directory of its own. It syncs under the seed template's\n  baseline reported above.\n\n" \
          "$n" "$HOME/$n"
      fi
      continue
    fi
    # Follows the mount symlink. An unmounted container leaves this
    # unreachable, and that is reported by name -- never as clean.
    if [ ! -d "$HOME/$n/" ]; then
      printf "Container '%s'\n  %s\n  UNREADABLE -- '%s' does not resolve to a directory (container not mounted).\n  Mount it and re-run; this is not a clean result.\n\n" \
        "$n" "$p" "$HOME/$n"
      continue
    fi
    if [ ! -f "$p" ] || [ ! -s "$p" ]; then
      printf "Container '%s'\n  %s\n  not seeded yet -- vera sync will seed it from the global template, or from\n  the current baseline if that template is empty.\n\n" \
        "$n" "$p"
      continue
    fi
    drifted=false
    report=$(report_one_profile "$p" "Container '$n'") || drifted=true
    [ "$drifted" = true ] && drift_count=$((drift_count + 1))
    if [ "$drifted" = true ] || [ "$only_drift" = false ]; then
      printf '%s\n\n' "$report"
    fi
  done

  if [ "$drift_count" -eq 0 ]; then
    echo "No baseline drift found."
  else
    echo "$drift_count profile(s) are missing baseline entries. Nothing was modified."
  fi
  # Diagnostic, not a gate: exit 0 either way.
  exit 0
}

# Node-level residue outside the unison directories in use -- the
# dormant unison directory and stray unison logs -- so a node cannot read
# "relocated everywhere" while still holding them. It also reports stray unison
# state: `.unison` dirs nothing reads and unison.log* below $HOME's top level
# (stray_unison_state), report-only, with the per-path `vera clean
# --retire` hint. It also lists the orphaned leftovers vera clean deletes
# (vera_orphans). Local only.
print_residue_diag() {
  local dormant logs stray orphans f kind p first l
  local o_class o_name o_path o_root o_peer o_note label
  dormant=$(dormant_unison_dir)
  logs=$(stray_unison_logs)
  stray=$(stray_unison_state)
  orphans=$(vera_orphans "$HOME")
  echo "== residue (this node) =="
  if [ -z "$dormant" ] && [ -z "$logs" ] && [ -z "$stray" ] && [ -z "$orphans" ]; then
    printf '  %-24s %s\n' "residue" "none (no dormant unison dir, no stray unison.log, no stray unison state, nothing orphaned)"
    return 0
  fi
  # Orphaned leftovers of a container or plain -d directory that is
  # gone, from vera_orphans, on the facts line vera clean prints
  # (orphan_reason).
  while IFS="$(printf '\t')" read -r o_class o_name o_path o_root o_peer o_note; do
    [ -n "$o_class" ] || continue
    case "$o_class" in
      dangling-symlink)  label="orphaned link" ;;
      empty-mount-dir)   label="orphaned mount dir" ;;
      vault-archive-*)   label="orphaned vault archive" ;;
      root-may-return)   label="vault archive" ;;
      vault-not-mounted) label="vault not inspected" ;;
      *)                 label="$o_class" ;;
    esac
    printf '  %-24s %s\n' "$label" "$o_path"
    printf '  %-24s %s\n' "" "$(orphan_reason "$o_class" "$o_name" "$o_path" "$o_root" "$o_peer" "$o_note")"
  done <<< "$orphans"
  if grep -q '^dangling-symlink\|^empty-mount-dir\|^vault-archive-' <<< "$orphans"; then
    echo "  - orphaned: remove with 'vera clean' (dry run first: 'vera clean --dry-run')"
  fi
  if [ -n "$dormant" ]; then
    printf '  %-24s %s\n' "dormant unison dir" "$dormant ($(archive_count "$dormant") archive(s)) -- never read while ~/.unison exists"
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf '  %-24s %s\n' "stray log" "$f ($(human_size "$(stat -f '%z' "$f" 2>/dev/null || stat -c '%s' "$f" 2>/dev/null)"))"
  done <<< "$logs"
  if [ -n "$dormant" ] || [ -n "$logs" ]; then
    echo "  - remove with 'vera clean' (dry run first: 'vera clean --dry-run')"
  fi
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    kind=${l%% *}; p=${l#* }
    first=true
    while IFS= read -r f; do
      if [ "$first" = true ]; then
        printf '  %-24s %s (%s)\n' "stray unison $kind" "$p" "$f"; first=false
      else
        printf '  %-24s %s\n' "" "archive ${f#root }"
      fi
    done < <(stray_path_summary "$p")
    printf '  %-24s %s\n' "" "- report-only; delete with: vera clean --retire $(shell_quote "$p")"
  done <<< "$stray"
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
      echo "No sync records found in mounted containers or the state vault. Nothing to diagnose."
      print_residue_diag
      exit 0
    fi
  elif [ ${#names[@]} -eq 0 ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && names+=("$n")
    done < <(discover_home_containers)
    if [ ${#names[@]} -eq 0 ]; then
      echo "No containers discovered under \$HOME (veracrypt --text --list has none there, or veracrypt is absent)."
      echo "Pass explicit container names, or --all to iterate every recorded name."
      print_residue_diag
      exit 0
    fi
  fi

  for n in "${names[@]}"; do
    print_container_diag "$n" "$host"
  done
  print_residue_diag
}

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }

case "${1:-}" in
  -h|--help|"") usage_main; exit 0 ;;
  sync) shift; cmd_sync "$@" ;;
  profile) shift; cmd_profile "$@" ;;
  *) echo "Error: unknown subcommand '$1'" >&2; usage_main >&2; exit 2 ;;
esac
