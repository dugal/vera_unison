#!/usr/bin/env bash
#
# sync_volumes.sh
#
# Purpose:
# A comprehensive script to synchronize directories from the home directory
# to either:
#   1) A locally mounted SSD at /Volumes/<SSD_NAME>, or
#   2) A remote host (via Unison + SSH).
#
# Key Points:
#   - VeraCrypt-mounted containers are discovered via `veracrypt --text --list`.
#   - In local mode, we only keep mount points under /Volumes/<SSD_NAME>.
#     * For discovered containers, we expect a symbolic link at /Volumes/<SSD_NAME>/<container_name>.
#   - In remote mode, by default we only include containers whose *container_path* matches
#     ^/Users/|^/home/|^/Volumes/Macintosh\ HD/, unless `-a` is given (include all).
#   - Additional directories (-d) are always synced from ~/dir_name to SSD or remote:
#     * If local: create directory on /Volumes/<SSD_NAME> if missing.
#     * If remote: rely on Unison to create on the remote side if permissions allow.
#
# Features:
#   -D / -E debug levels (print+run or print+skip)
#   -S => slow check (-fastcheck false)
#   -q => quiet mode => only errors/warnings, plus '-silent' for Unison
#   -i => interactive => prompt before each sync (incompatible with -q)
#   -a => all containers (remote mode) => skip local path filter
#   -A => pass -addversionno to unison (renamed from -V in v2.0.0)
#   -d => additional directories
#
##############################################################################
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} [-r <host>] [-a] [-d <dir>] [-D|-E] [-S] [-q] [-i] [-A] [-F <side>] [-X] [-h] [SSD_NAME]"
  echo "  -r <host>   Remote mode (e.g., user@server)"
  echo "  -a          All containers in remote mode (skip local path filter)."
  echo "  -d <dir>    Additional local directory to sync (repeatable)"
  echo "  -D          Debug level 1 (print+run)"
  echo "  -E          Debug level 2 (print+skip)"
  echo "  -S          Slow check (fastcheck false)"
  echo "  -q          Quiet mode (only errors/warnings, plus -silent in unison)"
  echo "  -i          Interactive mode (prompt before each sync)"
  echo "  -A          Add -addversionno to unison (use when remote unison version differs)"
  echo "  -F <side>   FORCE sync (DESTRUCTIVE: <side> overwrites the other side)."
  echo "              In -r mode <side> is 'local' or 'remote'."
  echo "              In SSD mode <side> is 'local' or 'ssd'."
  echo "              Passes -ignorearchives -force <winning_root> to unison."
  echo "              Prompts per volume; user must type the winning side keyword"
  echo "              to confirm. Incompatible with -q."
  echo "  -X          Skip remote-mount-detection check (use when remote does not run veracrypt)."
  echo "  -h          Show this help and exit"
  echo "  [SSD_NAME]  If local, name of SSD at /Volumes/<SSD_NAME>"
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} mySSD              # sync mounted containers to /Volumes/mySSD"
  echo "  ${VERA_PROG:-$0} -r user@host       # sync mounted containers to a remote host"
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

# Avoids unison implicitly loading the user's default.prf.
# Resolves the unison-dir per side via find_unison_dir rather than
# pinning to ~/.unison -- on macOS without a pre-existing ~/.unison/, unison
# resolves to ~/Library/Application Support/Unison/ natively, and we follow.
ensure_unison_profile() {
  local profile_dir
  profile_dir=$(find_unison_dir --create)
  local profile_file="$profile_dir/vera-sync.prf"
  # seed the baseline ignore profile when missing OR empty. The `-s`
  # test treats an empty file as uninitialized so v1.0.1+ users -- who already
  # have an empty vera-sync.prf from the managed-profile landing -- still get
  # the baseline ignores once IGNORE_PATTERNS is gone. Any non-empty
  # pre-existing profile is left untouched (the user extension point).
  if [[ ! -e "$profile_file" || ! -s "$profile_file" ]]; then
    write_baseline_profile "$profile_file"
  fi
}

# Probe the remote host for VeraCrypt-mounted container names.
#
# Pre-probes with `command -v veracrypt` so we can distinguish
# "veracrypt absent" from "veracrypt present but nothing mounted" --
# the two cases have different policies upstream.
#
# Prints one container name per line on stdout.
# Exit codes:
#   0  probe succeeded (output may be empty if nothing is mounted)
#   1  SSH itself failed (network, auth, host down -- ssh exit 255)
#   2  veracrypt not installed on the remote host
remote_mounted_containers() {
  local host="$1"
  local rc list_out

  ssh -o BatchMode=yes "$host" 'command -v veracrypt >/dev/null 2>&1'
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 255 ] && return 1
    return 2
  fi

  list_out=$(ssh -o BatchMode=yes "$host" 'veracrypt --text --list 2>/dev/null')
  rc=$?
  [ "$rc" -eq 255 ] && return 1

  [ -z "$list_out" ] && return 0

  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -lt 4 ] && continue
    basename "$4"
  done <<< "$list_out"
}

VERSION="v2.1.1"

# Per-repo outcome tracking.
# Parallel arrays indexed by repo iteration order.
OUTCOME_NAMES=()
OUTCOME_STATUSES=()
OUTCOME_DIAGS=()
ANY_FAILED=false

record_outcome() {
  OUTCOME_NAMES+=("$1")
  OUTCOME_STATUSES+=("$2")
  OUTCOME_DIAGS+=("${3:-}")
}

# Diagnostic signal patterns, as one already-lowercased ERE.
#
# Matched with awk against tolower($0) rather than `grep -i`, so the
# pattern must be written in lowercase and must avoid character classes whose
# meaning would change under lowercasing (e.g. [[:upper:]]). Add new
# alternations in lowercase.
UNISON_DIAG_RE='^(error|fatal error|failed|warning)|no archive files|archive[s]? .* lost|recovery procedure|to recover|conflict[s]?|skipping non-empty|connection .* failed|^ssh:|lost connection|permission denied|modified during synchronization|type .true. to'

# Extract actionable lines from unison's combined output, read from stdin.
# Emits at most the first six lines matching UNISON_DIAG_RE; if none matched,
# emits the last three non-blank lines, so a non-zero exit never goes
# unexplained in the summary.
#
# This is a streaming filter with bounded memory -- at most six
# matches and a three-slot ring are retained, so a multi-gigabyte sync costs
# no more than an empty one. It replaces a temp-file capture that wrote
# unison's full plaintext action log to /tmp and leaked it on any interrupt.
extract_unison_diagnostics() {
  # LC_ALL=C: matching is byte-wise ASCII, which is all UNISON_DIAG_RE needs.
  # It also drains ~30% faster than the inherited multibyte locale, and this filter
  # sits in unison's output path -- see the throughput note in the caller.
  LC_ALL=C awk -v re="$UNISON_DIAG_RE" '
    { if (nm < 6 && tolower($0) ~ re) m[nm++] = $0
      if (NF) t[(nt++) % 3] = $0 }
    END { if (nm) { for (i = 0; i < nm; i++) print m[i] }
          else { s = (nt > 3 ? nt - 3 : 0)
                 for (i = s; i < nt; i++) print t[i % 3] } }'
}

# Run unison for one repo. Honors DEBUG_LEVEL (0=run, 1=print+run,
# 2=print+skip). Live output reaches the terminal while a streaming filter
# extracts failure diagnostics from the same stream; nothing touches disk.
#
# Takes the command as an argv list ("$@"), not as a string to be
# eval'd. Container names and -d arguments reach unison as literal arguments,
# so a name containing a backtick, $(...), quote, or space is passed through
# rather than re-parsed by the shell.
#
# Sets globals:
#   LAST_UNISON_RC      numeric exit code from unison (0 if dry-run sentinel)
#   LAST_UNISON_DIAG    multi-line diagnostic excerpt (empty unless rc != 0)
#   LAST_UNISON_DRYRUN  true when DEBUG_LEVEL=2 short-circuited
run_unison_for_repo() {
  LAST_UNISON_RC=0
  LAST_UNISON_DIAG=""
  LAST_UNISON_DRYRUN=false

  if [ "${DEBUG_LEVEL:-0}" -gt 0 ]; then
    # Rendered with %q rather than interpolated, so argument boundaries stay
    # visible and the line is unambiguous. No password passes through this
    # command -- unison takes credentials from ssh, not argv.
    echo "[DEBUG] Would run: $(printf '%q ' "$@")"
  fi
  if [ "${DEBUG_LEVEL:-0}" -ge 2 ]; then
    echo "[DEBUG] Skipping execution (debug level 2)."
    LAST_UNISON_DRYRUN=true
    return 0
  fi

  # fd 3 carries this function's stdout into the pipeline, so `tee` keeps the
  # live terminal output while the diagnostic filter consumes the same stream
  # and yields only the handful of lines the per-repo summary needs.
  # PIPESTATUS[0] is unison's own status, not tee's or awk's.
  local diag
  { diag=$( "$@" 2>&1 | tee /dev/fd/3 | extract_unison_diagnostics
            exit "${PIPESTATUS[0]}" ); LAST_UNISON_RC=$?; } 3>&1
  if [ "$LAST_UNISON_RC" -ne 0 ]; then
    LAST_UNISON_DIAG="$diag"
  fi
}

ADDITIONAL_DIRS=()
ALL_CONTAINERS=false
REMOTE_MODE=false
REMOTE_HOST=""
DEBUG_LEVEL=0  # 0 => none, 1 => print+run, 2 => print+skip
QUIET_MODE=false
SLOW_CHECK=false
INTERACTIVE_MODE=false
ADD_VERSIONNO=false
FORCE_SIDE=""
SKIP_REMOTE_MOUNT_CHECK=false
SSD_NAME=""
BASE_DIR=""

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
# -A replaces the former -V (unison -addversionno); -V clashed with
# the conventional short form of --version.
while getopts "hr:ad:DESqiAF:X" opt; do
  case $opt in
    h) usage; exit 0 ;;
    r) REMOTE_MODE=true; REMOTE_HOST="$OPTARG" ;;
    a) ALL_CONTAINERS=true ;;
    d) ADDITIONAL_DIRS+=("$OPTARG") ;;
    D) DEBUG_LEVEL=1 ;;
    E) DEBUG_LEVEL=2 ;;
    S) SLOW_CHECK=true ;;
    q) QUIET_MODE=true ;;
    i) INTERACTIVE_MODE=true ;;
    A) ADD_VERSIONNO=true ;;
    F) FORCE_SIDE="$OPTARG" ;;
    X) SKIP_REMOTE_MOUNT_CHECK=true ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

if [ "$INTERACTIVE_MODE" = true ] && [ "$QUIET_MODE" = true ]; then
  error_msg "Cannot use -i (interactive) with -q (quiet)."
  exit 1
fi

if [ -n "$FORCE_SIDE" ] && [ "$QUIET_MODE" = true ]; then
  error_msg "Cannot use -F (force) with -q (quiet): forced sync requires per-volume confirmation."
  exit 1
fi

# validate -F <side> keyword against the inferred mode. Mode is
# inferred from -r: present -> remote mode (local|remote); absent -> SSD
# mode (local|ssd).
if [ -n "$FORCE_SIDE" ]; then
  if [ "$REMOTE_MODE" = true ]; then
    case "$FORCE_SIDE" in
      local|remote) ;;
      ssd)
        error_msg "-F ssd is only valid in SSD mode (without -r)."
        exit 1
        ;;
      *)
        error_msg "-F: invalid side '$FORCE_SIDE'. Valid keywords in remote mode: local, remote."
        exit 1
        ;;
    esac
  else
    case "$FORCE_SIDE" in
      local|ssd) ;;
      remote)
        error_msg "-F remote is only valid with -r (remote mode)."
        exit 1
        ;;
      *)
        error_msg "-F: invalid side '$FORCE_SIDE'. Valid keywords in SSD mode: local, ssd."
        exit 1
        ;;
    esac
  fi
fi

# Rule 1: derive HOME_DIR from the OS user record so that mount-aliased
# entry paths (/Users/<login>/...) resolve to the canonical home (/Users/<canonical>/...).
HOME_DIR=$(canonical_home_local)
if [ -z "$HOME_DIR" ]; then
  error_msg "Could not determine canonical home for $(id -un) via dscl."
  error_msg "vera-sync requires macOS user record lookup to work."
  exit 1
fi

# Determine local vs remote
if [ "$REMOTE_MODE" = true ]; then
  if [ $# -gt 0 ]; then
    warn_msg "Extra arguments ignored in remote mode: $*"
  fi
  info_msg "Operating in remote mode. Host: $REMOTE_HOST"
  # Rules 5+6: canonicalize the host string via `ssh -G` and build the
  # unison URL with a relative path (the remote symlink layer resolves on-disk).
  CANONICAL_REMOTE=$(canonical_ssh_url "$REMOTE_HOST")
  if [ -z "$CANONICAL_REMOTE" ]; then
    error_msg "Could not derive canonical SSH URL for '$REMOTE_HOST' via 'ssh -G'."
    exit 1
  fi
  if [ "$CANONICAL_REMOTE" != "ssh://$REMOTE_HOST" ]; then
    info_msg "Canonicalized -r $REMOTE_HOST -> $CANONICAL_REMOTE"
  fi
  BASE_DIR="$CANONICAL_REMOTE"
else
  # local => need SSD_NAME
  SSD_NAME="${1:-}"
  if [ -z "$SSD_NAME" ]; then
    error_msg "Missing SSD_NAME for local mode."
    usage >&2
    exit 1
  fi
  BASE_DIR="/Volumes/$SSD_NAME"
  if [ ! -d "$BASE_DIR" ]; then
    error_msg "SSD '$SSD_NAME' not mounted at '$BASE_DIR'."
    exit 1
  fi
  # Rule 4: ordinal-suffixed sibling indicates stale mount; refuse.
  drifted=$(detect_ssd_ordinal_drift "$SSD_NAME")
  if [ -n "$drifted" ]; then
    error_msg "Refusing to sync via SSD '$SSD_NAME': ordinal-suffixed mount detected at '$drifted'."
    error_msg "Eject the SSD and remount it cleanly, or run 'vera-unmount $SSD_NAME' first."
    exit 1
  fi
  info_msg "Operating in local mode, SSD path: $BASE_DIR"
fi

#  Discover VeraCrypt Containers

VC_CONTAINERS=()

while IFS= read -r line; do
  # Split into fields
  set -- $line
  [ $# -lt 4 ] && continue  # skip malformed lines

  container_path="$2"
  mount_point="$4"

  if [ "$REMOTE_MODE" = false ]; then
    # local => only keep if mount_point starts with $BASE_DIR
    if [[ "$mount_point" == "$BASE_DIR"* ]]; then
      # We'll store the "basename" => container name
      c_name="$(basename "$mount_point")"
      VC_CONTAINERS+=("$c_name")
    fi
  else
    # remote => if -a => keep all
    # else => filter container_path
    if [ "$ALL_CONTAINERS" = true ]; then
      c_name="$(basename "$mount_point")"
      VC_CONTAINERS+=("$c_name")
    else
      if [[ "$container_path" =~ ^/Users/ ]] \
         || [[ "$container_path" =~ ^/home/ ]] \
         || [[ "$container_path" =~ ^/Volumes/Macintosh\ HD/ ]]; then
        c_name="$(basename "$mount_point")"
        VC_CONTAINERS+=("$c_name")
      fi
    fi
  fi
done < <(veracrypt --text --list 2>/dev/null)

# Print discovered volumes
if [ ${#VC_CONTAINERS[@]} -gt 0 ]; then
  info_msg "Discovered VeraCrypt container(s): ${VC_CONTAINERS[*]}"
  info_msg
else
  info_msg "No VeraCrypt containers discovered (or none match filters)."
fi

# Probe remote for mounted containers. Hard-fail on SSH error
# or veracrypt absent; -X bypasses entirely. Additional -d dirs are
# never gated by this check.
REMOTE_MOUNTED=()
SKIPPED_REMOTE_UNMOUNTED=()
if [ "$REMOTE_MODE" = true ] && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
  info_msg "Probing remote '$REMOTE_HOST' for mounted containers..."
  remote_list=$(remote_mounted_containers "$REMOTE_HOST")
  probe_rc=$?
  case "$probe_rc" in
    0)
      while IFS= read -r _rname; do
        [ -n "$_rname" ] && REMOTE_MOUNTED+=("$_rname")
      done <<< "$remote_list"
      if [ ${#REMOTE_MOUNTED[@]} -gt 0 ]; then
        info_msg "Remote mounted container(s): ${REMOTE_MOUNTED[*]}"
      else
        info_msg "Remote has no containers mounted."
      fi
      ;;
    1)
      error_msg "SSH to '$REMOTE_HOST' failed; cannot determine remote mount state."
      exit 1
      ;;
    2)
      error_msg "veracrypt not installed on remote '$REMOTE_HOST'. Use -X to skip this check."
      exit 1
      ;;
  esac
fi

# capture local unison version (used by version-match preflight and
# by the cached canonical tuple).
local_unison_ver=$(local_unison_version)
if [ -z "$local_unison_ver" ]; then
  error_msg "Could not determine local unison version. Is 'unison' installed?"
  exit 1
fi

# unison version skew check (remote mode). Empirically, small skew
# (e.g., 2.54.0 vs 2.53.8) syncs cleanly, so a mismatch is a warning rather
# than a refusal. The warning still surfaces drift so the user can keep the
# two sides from getting too far apart.
if [ "$REMOTE_MODE" = true ]; then
  remote_unison_ver=$(remote_unison_version "$REMOTE_HOST")
  if [ -z "$remote_unison_ver" ]; then
    error_msg "Could not determine remote unison version on '$REMOTE_HOST'."
    error_msg "Verify SSH access and that 'unison' is installed on the remote."
    exit 1
  fi
  if [ "$local_unison_ver" != "$remote_unison_ver" ]; then
    warn_msg "Unison version skew: local=$local_unison_ver, remote ($REMOTE_HOST)=$remote_unison_ver."
    warn_msg "Small skew typically syncs cleanly; large skew risks 'No archive' errors."
    warn_msg "Keep the two sides aligned (e.g., 'brew upgrade unison' on the older side)."
  else
    info_msg "Unison version match: $local_unison_ver"
  fi
fi

# Build Final List of Directories to Sync
DIRS_TO_SYNC=()
DIRS_TO_SYNC+=("${VC_CONTAINERS[@]}")
DIRS_TO_SYNC+=("${ADDITIONAL_DIRS[@]}")

if [ ${#DIRS_TO_SYNC[@]} -eq 0 ]; then
  info_msg "No directories found or specified."
  exit 0
fi

ensure_unison_profile

# Build unison flags from common
UNISON_FLAGS=($(build_unison_flags))
if [ "$ADD_VERSIONNO" = true ]; then
  UNISON_FLAGS+=("-addversionno")
fi

for dir_name in "${DIRS_TO_SYNC[@]}"; do
  source_dir="$HOME_DIR/$dir_name"

  is_additional=false
  if [[ " ${ADDITIONAL_DIRS[*]} " == *" $dir_name "* ]]; then
    is_additional=true
  fi

  if [ ! -d "$source_dir" ]; then
    warn_msg "Local source '$source_dir' does not exist. Skipping '$dir_name'."
    record_outcome "$dir_name" "skipped: source missing"
    echo
    continue
  fi

  # Rule 3: VC names must be symlinks on both sides; -d names exempt.
  # Remote-side check is gated by -X (same opt-out as the VC mount probe).
  if [ "$is_additional" = false ]; then
    if ! check_vc_symlink_local "$HOME_DIR" "$dir_name"; then
      warn_msg "Refusing to sync '$dir_name': '$HOME_DIR/$dir_name' is not a symlink (expected VC mount layer)."
      record_outcome "$dir_name" "skipped: local symlink missing"
      echo
      continue
    fi
    if [ "$REMOTE_MODE" = true ] && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
      if ! check_vc_symlink_remote "$REMOTE_HOST" "$dir_name"; then
        warn_msg "Refusing to sync '$dir_name': remote '\$HOME/$dir_name' is not a symlink on $REMOTE_HOST."
        record_outcome "$dir_name" "skipped: remote symlink missing"
        echo
        continue
      fi
    fi
  fi

  # -d names are exempt from the local-side VC checks
  # above. If the remote symlink exists but the corresponding container
  # is NOT currently mounted, unison would write into the mount-point
  # host directory and those bytes would be shadowed once the container
  # is mounted later -- refuse this narrow sub-case.
  #
  # When the remote VC is currently mounted, the symlink resolves
  # through to the decrypted layer; the sync is the intended
  # plain-dir-to-decrypted-layer flow -- proceed. The reverse-direction
  # hazard (local VC mount + remote plain dir) is prevented by the
  # non-`-d` flow's VC symlink + remote-mount checks above.
  #
  # -X bypasses (same opt-out as the symlink checks).
  if [ "$is_additional" = true ] \
     && [ "$REMOTE_MODE" = true ] \
     && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
    remote_is_mounted=false
    for _rname in "${REMOTE_MOUNTED[@]}"; do
      if [ "$_rname" = "$dir_name" ]; then
        remote_is_mounted=true
        break
      fi
    done
    if [ "$remote_is_mounted" = false ] \
       && check_vc_symlink_remote "$REMOTE_HOST" "$dir_name"; then
      warn_msg "Refusing to sync '-d $dir_name': remote '\$HOME/$dir_name' on $REMOTE_HOST is an unmounted VeraCrypt mount-point symlink."
      warn_msg "Syncing now would write into the mount-point host directory; those bytes would be shadowed once the container is mounted. Mount the remote container first, or pick a different name."
      record_outcome "$dir_name" "skipped: -d remote unmounted vc symlink"
      echo
      continue
    fi
  fi

  dest_dir="$BASE_DIR/$dir_name"

  # cached canonical tuple is diagnostic-only.
  # Emit canonicalization-diff messages so the user sees input drift since
  # the last successful sync; print a first-sync notice when no cache exists.
  # Archive presence is unison's concern, not vera-sync's.
  CACHE_FILE_PATH=$(vera_sync_cache_file "$dir_name")
  emit_canonicalization_diff "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver"
  if [ ! -f "$CACHE_FILE_PATH" ]; then
    info_msg "First sync for '$dir_name' -- unison archive will be created."
  fi

  if [ "$REMOTE_MODE" = true ]; then
    # skip if remote container is not mounted (unless -X or
    # this is an additional -d directory, which is not a veracrypt
    # container and is not subject to the check). When the
    # literal match fails but a case-insensitive match exists, surface
    # the mismatch explicitly instead of the misleading "not mounted"
    # message; -X bypasses both branches.
    if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
      if [ "$is_additional" = false ]; then
        remote_has=false
        remote_case_mismatch=""
        _dir_name_lc=$(printf '%s' "$dir_name" | tr '[:upper:]' '[:lower:]')
        for _rname in "${REMOTE_MOUNTED[@]}"; do
          if [ "$_rname" = "$dir_name" ]; then
            remote_has=true
            break
          fi
          _rname_lc=$(printf '%s' "$_rname" | tr '[:upper:]' '[:lower:]')
          if [ "$_rname_lc" = "$_dir_name_lc" ]; then
            remote_case_mismatch="$_rname"
          fi
        done
        if [ "$remote_has" = false ]; then
          if [ -n "$remote_case_mismatch" ]; then
            warn_msg "Container '$dir_name' has case-mismatched remote form '$remote_case_mismatch' on '$REMOTE_HOST'; skipping."
            warn_msg "Rename one side to match (case matters for archive-hash stability)."
            record_outcome "$dir_name" "skipped: case mismatch"
          else
            warn_msg "Container '$dir_name' not mounted on remote; skipping."
            SKIPPED_REMOTE_UNMOUNTED+=("$dir_name")
            record_outcome "$dir_name" "skipped: remote unmounted"
          fi
          echo
          continue
        fi
      fi
    fi

    dest_dir="$BASE_DIR/$dir_name"
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        win_label="local"
        win_path="$source_dir"
        lose_label="remote"
        lose_path="$dest_dir"
      else
        win_label="remote"
        win_path="$dest_dir"
        lose_label="local"
        lose_path="$source_dir"
      fi
      echo "FORCED SYNC"
      echo "  Winning side: $win_label ($win_path)"
      echo "  Losing side:  $lose_label ($lose_path)"
      echo "  Effect: all content present on $lose_label but not $win_label"
      echo "          will be DELETED. All content on $win_label will overwrite"
      echo "          $lose_label."
      echo "This cannot be undone."
      echo "Type the winning side keyword to confirm (or anything else to skip): "
      read -r ans
      if [ "$ans" != "$win_label" ]; then
        echo "Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: declined"
        echo
        continue
      fi
    elif [ "$INTERACTIVE_MODE" = true ]; then
      echo "Synchronizing local '$source_dir' -> remote '$dest_dir'..."
      read -p "Proceed? [y/N] " ans
      case "$ans" in
        [yY][eE][sS]|[yY]) echo "Continuing..." ;;
        *)  echo "Skipping '$dir_name'."
            record_outcome "$dir_name" "skipped: declined"
            echo; continue ;;
      esac
    else
      info_msg "Synchronizing '$source_dir' -> '$dest_dir'..."
    fi

    # run unison
    EXTRA_FLAGS=()
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$source_dir")
      else
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$dest_dir")
      fi
    fi
    run_unison_for_repo unison vera-sync "${UNISON_FLAGS[@]}" "${EXTRA_FLAGS[@]}" \
      -sshargs -C "$source_dir" "$dest_dir"
    if [ "$LAST_UNISON_DRYRUN" = true ]; then
      record_outcome "$dir_name" "dry-run"
    elif [ "$LAST_UNISON_RC" -eq 0 ]; then
      record_outcome "$dir_name" "ok"
      # Rule 7: refresh cached canonical tuple from observed state.
      l_hash=$(capture_local_archive_hash)
      r_hash=""
      if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
        r_hash=$(capture_remote_archive_hash "$REMOTE_HOST")
      fi
      write_cached_tuple "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver" "$l_hash" "$r_hash" || true
    else
      record_outcome "$dir_name" "fail rc=$LAST_UNISON_RC" "$LAST_UNISON_DIAG"
      ANY_FAILED=true
    fi
    echo
  else
    # local
    dest_dir="$BASE_DIR/$dir_name"

    # If it's an additional dir, create on SSD if needed
    if [[ " ${ADDITIONAL_DIRS[*]} " == *" $dir_name "* ]]; then
      if [ ! -d "$dest_dir" ] && [ ! -L "$dest_dir" ]; then
        info_msg "Creating destination directory '$dest_dir'..."
        run_cmd_with_optional_sudo false mkdir -p "$dest_dir"
      fi
    else
      # If you expect a symlink for VeraCrypt, you can do that check here
      if [ ! -L "$dest_dir" ]; then
        warn_msg "Symbolic link '$dest_dir' does not exist. Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: symlink missing"
        echo
        continue
      fi
    fi

    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        win_label="local"
        win_path="$source_dir"
        lose_label="ssd"
        lose_path="$dest_dir"
      else
        win_label="ssd"
        win_path="$dest_dir"
        lose_label="local"
        lose_path="$source_dir"
      fi
      echo "FORCED SYNC"
      echo "  Winning side: $win_label ($win_path)"
      echo "  Losing side:  $lose_label ($lose_path)"
      echo "  Effect: all content present on $lose_label but not $win_label"
      echo "          will be DELETED. All content on $win_label will overwrite"
      echo "          $lose_label."
      echo "This cannot be undone."
      echo "Type the winning side keyword to confirm (or anything else to skip): "
      read -r ans
      if [ "$ans" != "$win_label" ]; then
        echo "Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: declined"
        echo
        continue
      fi
    elif [ "$INTERACTIVE_MODE" = true ]; then
      echo "Synchronizing local '$source_dir' -> '$dest_dir'..."
      read -p "Proceed? [y/N] " ans
      case "$ans" in
        [yY][eE][sS]|[yY]) echo "Continuing..." ;;
        *)  echo "Skipping '$dir_name'."
            record_outcome "$dir_name" "skipped: declined"
            echo; continue ;;
      esac
    else
      info_msg "Synchronizing '$source_dir' -> '$dest_dir'..."
    fi

    EXTRA_FLAGS=()
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$source_dir")
      else
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$dest_dir")
      fi
    fi
    run_unison_for_repo unison vera-sync "${UNISON_FLAGS[@]}" "${EXTRA_FLAGS[@]}" \
      "$source_dir" "$dest_dir"
    if [ "$LAST_UNISON_DRYRUN" = true ]; then
      record_outcome "$dir_name" "dry-run"
    elif [ "$LAST_UNISON_RC" -eq 0 ]; then
      record_outcome "$dir_name" "ok"
      # Rule 7: refresh cached canonical tuple from observed state.
      # Local SSD mode has no separate remote; remote_archive_hash stays empty.
      l_hash=$(capture_local_archive_hash)
      write_cached_tuple "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver" "$l_hash" "" || true
    else
      record_outcome "$dir_name" "fail rc=$LAST_UNISON_RC" "$LAST_UNISON_DIAG"
      ANY_FAILED=true
    fi
    echo
  fi
done

# Per-repository outcome summary. Printed unconditionally, even
# under -q, to give an at-a-glance recap after the dense unison output.
if [ ${#OUTCOME_NAMES[@]} -gt 0 ]; then
  echo
  echo "Per-repository outcomes:"
  maxlen=0
  for st in "${OUTCOME_STATUSES[@]}"; do
    [ "${#st}" -gt "$maxlen" ] && maxlen=${#st}
  done
  for i in "${!OUTCOME_NAMES[@]}"; do
    printf '  %-*s  %s\n' "$maxlen" "${OUTCOME_STATUSES[i]}" "${OUTCOME_NAMES[i]}"
    if [ -n "${OUTCOME_DIAGS[i]}" ]; then
      while IFS= read -r diag_line; do
        [ -n "$diag_line" ] && echo "      $diag_line"
      done <<< "${OUTCOME_DIAGS[i]}"
    fi
  done
fi

if [ ${#SKIPPED_REMOTE_UNMOUNTED[@]} -gt 0 ]; then
  # Always print, even under -q (Design Decision 3).
  echo "Skipped ${#SKIPPED_REMOTE_UNMOUNTED[@]} container(s) not mounted on remote: ${SKIPPED_REMOTE_UNMOUNTED[*]}"
fi

info_msg "Synchronization complete."

if [ "$ANY_FAILED" = true ]; then
  exit 1
fi

