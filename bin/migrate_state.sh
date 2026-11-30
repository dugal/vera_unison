#!/usr/bin/env bash
#
# migrate_state.sh
#
# Purpose:
#   `vera migrate-state`. Moves each mounted container's unison
#   archives out of the plaintext default unison directory and into the
#   container's own state directory (<mount>/<name>/.unison, the sibling of
#   the replica root), so `vera sync` relocates that side from then on.
#
# Design decisions:
#   - Walks every container under $HOME, the way `vera mount` does; `-c`
#     narrows the run. No SSD_NAME: `vera sync SSD` keeps both of an SSD
#     pair's archives in the HOME-side container's state directory.
#   - Identifies archives by reading their headers, which name the archive's
#     own root and both roots of its pair. An ar* belongs to a container when
#     the container's current resolved root is the archive's root or a
#     same-host root of its pair -- which covers SSD pairs (two local
#     archives), every remote peer, and past pairs, with no list of peers.
#     Never `unison -showarchive` (it runs a real sync) and never the cached
#     tuple (one hash, and an SSD pair has two). Each fp* travels with its
#     same-hash ar*.
#   - Refuses to move what it cannot positively identify: an unreadable
#     header, or one that names the container but not its current root, is
#     reported and left in place.
#   - Leaves a mixed pair in place (temporary, until vera sync can relocate the far side of such a pairing): an
#     archive whose other root is not container-shaped (<...>/<name>/<name>)
#     belongs to a pair synced from a `-d` plain directory, whose initiator
#     never points this node at the state directory.
#   - Staged, verified move: copy into <state>/.migrate-staging, compare,
#     rename into place (fp* before ar*, signals held off), and only then
#     unlink the sources (fp* before ar*). While the staging directory
#     exists `vera sync` skips the container, so no sync ever sees half a
#     pair; a re-run resumes from whatever an interruption left.
#   - Scaffolding, not a standing capability: unison rejects an archive
#     renamed to another pair's hashcode (Q1), so this only moves state, it
#     never re-homes it.
#

usage() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [-v <volume_dir>] [-m <mount_dir>] [-c <name>]... [--dry-run] [--yes] [-D|-E] [-h]
  Move each mounted container's unison archives from the plaintext unison
  directory into the container's state directory (<mount>/<name>/.unison).
  Walks the containers under \$HOME; run it once on every node that syncs.

  -v <dir>   Volume directory under \$HOME (default: volume)
  -m <dir>   Mount directory under \$HOME (default: mount)
  -c <name>  Only this container (repeatable). A name with no container
             under \$HOME is an error, reported before anything moves.
  --dry-run  Print the plan and exit; change nothing.
  --yes      Do not prompt per container (unattended).
  -D         Debug level 1 (print+run)
  -E         Debug level 2 (print+skip)
  -h         Show this help and exit

  Archives are identified from their headers. One that cannot be positively
  identified is reported and left in place. A container that is not mounted
  is skipped. Exit status is non-zero if any container failed.

Examples:
  ${VERA_PROG:-$0} --dry-run         # show what would move, for every container
  ${VERA_PROG:-$0}                   # migrate every mounted container, prompting
  ${VERA_PROG:-$0} -c personal --yes # migrate only 'personal', no prompt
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

VERSION="v2.3.2"

# Defaults
VOLUME_DIR="volume"
MOUNT_DIR="mount"
DEBUG_LEVEL=0
QUIET_MODE=false
DRY_RUN=false
ASSUME_YES=false
ONLY_NAMES=()

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }

# Long options are stripped before getopts (short options only).
_args=()
for _a in "$@"; do
  case "$_a" in
    --dry-run) DRY_RUN=true ;;
    --yes)     ASSUME_YES=true ;;
    --help)    usage; exit 0 ;;
    --*)       error_msg "Unknown option '$_a'."; usage >&2; exit 1 ;;
    *)         _args+=("$_a") ;;
  esac
done
set -- ${_args+"${_args[@]}"}

while getopts "hv:m:c:DE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    v) VOLUME_DIR="$OPTARG" ;;
    m) MOUNT_DIR="$OPTARG" ;;
    c) ONLY_NAMES+=("$OPTARG") ;;
    D) DEBUG_LEVEL=1 ;;
    E) DEBUG_LEVEL=2 ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -gt 0 ]; then
  error_msg "Unexpected argument '$1'. migrate-state takes no SSD_NAME: an SSD pair's archives belong in the home-side container."
  usage >&2
  exit 1
fi

BASE_DIR="$HOME"
VOLUME_PATH="$BASE_DIR/$VOLUME_DIR"
MOUNT_PATH="$BASE_DIR/$MOUNT_DIR"

if [ ! -d "$VOLUME_PATH" ]; then
  error_msg "Volume directory '$VOLUME_PATH' does not exist."
  exit 1
fi

in_list() {
  local needle="$1" x
  shift
  for x in "$@"; do [ "$x" = "$needle" ] && return 0; done
  return 1
}

# Containers under the base, named as `vera mount` names them.
ALL_NAMES=()
for container_file in "$VOLUME_PATH"/*; do
  [ -f "$container_file" ] || continue
  n="$(basename "$container_file")"
  n="${n%.*}"
  in_list "$n" ${ALL_NAMES+"${ALL_NAMES[@]}"} || ALL_NAMES+=("$n")
done

# -c names are validated before anything is read or moved.
SELECTED=()
if [ ${#ONLY_NAMES[@]} -gt 0 ]; then
  bad=false
  for n in "${ONLY_NAMES[@]}"; do
    if ! in_list "$n" ${ALL_NAMES+"${ALL_NAMES[@]}"}; then
      error_msg "No container named '$n' under '$VOLUME_PATH'."
      bad=true
    fi
  done
  [ "$bad" = true ] && exit 1
  for n in "${ONLY_NAMES[@]}"; do
    in_list "$n" ${SELECTED+"${SELECTED[@]}"} || SELECTED+=("$n")
  done
else
  SELECTED=(${ALL_NAMES+"${ALL_NAMES[@]}"})
fi

if [ ${#SELECTED[@]} -eq 0 ]; then
  info_msg "No containers found under '$VOLUME_PATH'. Nothing to do."
  exit 0
fi

# The plaintext directory the archives move OUT of: unison's own default
# cascade on this node, the directory an un-migrated `vera sync` uses.
SRC_DIR=$(find_unison_dir)
SRC_REAL=""
[ -d "$SRC_DIR" ] && SRC_REAL=$(cd -P "$SRC_DIR" && pwd -P)

VC_LIST=$(veracrypt --text --list 2>/dev/null)

# True when `veracrypt --list` shows <mount_point> as a mount point (the
# last field of a listing line).
is_mounted_at() {
  local mp="$1" line
  while IFS= read -r line; do
    [[ "$line" == *" $mp" ]] && return 0
  done <<< "$VC_LIST"
  return 1
}

#############################################################################
# Read every ar* header in the source directory once.
#############################################################################
AR_FILE=(); AR_RH=(); AR_RP=(); AR_H1=(); AR_P1=(); AR_H2=(); AR_P2=()
UNKNOWN_AR=()
if [ -n "$SRC_REAL" ]; then
  for f in "$SRC_REAL"/ar*; do
    [ -f "$f" ] || continue
    hdr=$(archive_header_roots "$f") || { UNKNOWN_AR+=("$(basename "$f")"); continue; }
    {
      IFS= read -r rh; IFS= read -r rp
      IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2
    } <<< "$hdr"
    AR_FILE+=("$(basename "$f")")
    AR_RH+=("$rh"); AR_RP+=("$rp")
    AR_H1+=("$h1"); AR_P1+=("$p1")
    AR_H2+=("$h2"); AR_P2+=("$p2")
  done
fi

# True when <path> has a component equal to <name>.
path_names_container() {
  local path="$1" name="$2"
  [[ "/$path/" == *"/$name/"* ]]
}

#############################################################################
# Per-container plan. Sets, for one container:
#   P_STATUS   empty when there is work or a no-op to report; otherwise the
#              final outcome (skipped / fail) decided at planning time
#   P_ROOT     its current resolved root (what unison records)
#   P_STATE    its state directory (resolved path)
#   P_FP P_AR  basenames to move, fp* and ar* separately
#   P_INPLACE  basenames already identical in the state directory (only the
#              source unlink remains -- an interrupted run's tail)
#   P_STAGE_RM staged leftovers to discard (partial or stale copies)
#   P_SUSPECT  "ar<hash>: <reason>" lines, left in place
#   P_PEERS    peer hosts that hold the other side of a pair
#############################################################################
plan_container() {
  local name="$1"
  P_STATUS=""; P_ROOT=""; P_STATE=""
  P_FP=(); P_AR=(); P_INPLACE=(); P_STAGE_RM=(); P_SUSPECT=(); P_PEERS=()

  local mp="$MOUNT_PATH/$name"
  if ! is_mounted_at "$mp"; then
    P_STATUS="skipped: not mounted"
    return
  fi
  if ! is_container_symlink "$name" "$BASE_DIR" || [ ! -d "$BASE_DIR/$name" ]; then
    P_STATUS="fail: $BASE_DIR/$name is not the mount symlink"
    return
  fi
  P_ROOT=$(cd -P "$BASE_DIR/$name" && pwd -P)
  P_STATE="$(dirname "$P_ROOT")/.unison"

  if [ -n "$SRC_REAL" ] && [ "$SRC_REAL" = "$P_STATE" ]; then
    return   # $UNISON already points into this container
  fi

  local i hash files=() f
  for i in ${AR_FILE+"${!AR_FILE[@]}"}; do
    local rh="${AR_RH[i]}" rp="${AR_RP[i]}"
    if header_fields_name_root "$rh" "$rp" "${AR_H1[i]}" "${AR_P1[i]}" \
         "${AR_H2[i]}" "${AR_P2[i]}" "$P_ROOT"; then
      # Mixed-pair guard (a stopgap until vera sync handles such pairings). The pair's other
      # root must be container-shaped -- <mount>/<name>/<name>, the layout
      # `vera mount` leaves on every node and on an SSD. Otherwise the pair
      # is synced from a host whose side is a `-d` plain directory, and
      # `vera sync` there never points this node at the state directory, so
      # moving the archive breaks the pair (unison: "inconsistent state").
      # A planned change makes `vera sync` dictate the peer's placement for `-d`
      # initiators; it removes this guard.
      local oh op
      if [ "${AR_H1[i]}" = "$rh" ] && [ "${AR_P1[i]}" = "$P_ROOT" ]; then
        oh="${AR_H2[i]}"; op="${AR_P2[i]}"
      else
        oh="${AR_H1[i]}"; op="${AR_P1[i]}"
      fi
      if [[ "$op" != */"$name"/"$name" ]]; then
        P_SUSPECT+=("${AR_FILE[i]}: other root //$oh/$op is not a container mount; moving it would break syncs started from $oh with -d")
        continue
      fi
      hash="${AR_FILE[i]#ar}"
      if [ -e "$SRC_REAL/lk$hash" ]; then
        P_STATUS="fail: unison lock '$SRC_REAL/lk$hash' present (is unison running?)"
        return
      fi
      P_AR+=("ar$hash")
      [ -f "$SRC_REAL/fp$hash" ] && P_FP+=("fp$hash")
      local h
      for h in "${AR_H1[i]}" "${AR_H2[i]}"; do
        if [ "$h" != "$rh" ] && ! in_list "$h" ${P_PEERS+"${P_PEERS[@]}"}; then
          P_PEERS+=("$h")
        fi
      done
    elif path_names_container "$rp" "$name" || path_names_container "${AR_P1[i]}" "$name" \
         || path_names_container "${AR_P2[i]}" "$name"; then
      P_SUSPECT+=("${AR_FILE[i]}: names '$name' but not its current root (archive root $rp)")
    fi
  done

  # Already in the state directory: identical means only the source unlink
  # is left; different means the container has synced from its state
  # directory since, and the legacy copy is not ours to overwrite.
  local moving=()
  for f in ${P_FP+"${P_FP[@]}"} ${P_AR+"${P_AR[@]}"}; do
    if [ -e "$P_STATE/$f" ]; then
      if cmp -s "$SRC_REAL/$f" "$P_STATE/$f"; then
        P_INPLACE+=("$f")
      else
        P_STATUS="fail: '$P_STATE/$f' already exists and differs from '$SRC_REAL/$f'; left both in place"
        return
      fi
    else
      moving+=("$f")
    fi
  done
  local keep_fp=() keep_ar=()
  for f in ${P_FP+"${P_FP[@]}"}; do in_list "$f" ${moving+"${moving[@]}"} && keep_fp+=("$f"); done
  for f in ${P_AR+"${P_AR[@]}"}; do in_list "$f" ${moving+"${moving[@]}"} && keep_ar+=("$f"); done
  P_FP=(${keep_fp+"${keep_fp[@]}"}); P_AR=(${keep_ar+"${keep_ar[@]}"})

  # Leftovers from an interrupted run. A staged copy identical to its
  # source is reused; a partial or stale one is discarded (the source is
  # authoritative while it exists). A staged file with no source and no
  # placed copy is the only copy of something: refuse rather than guess.
  local staging="$P_STATE/$MIGRATE_STAGING_NAME" s b
  if [ -d "$staging" ]; then
    for s in "$staging"/* "$staging"/.[!.]*; do
      [ -e "$s" ] || continue
      b=$(basename "$s")
      if in_list "$b" ${moving+"${moving[@]}"}; then
        cmp -s "$s" "$SRC_REAL/$b" || P_STAGE_RM+=("$b")
      elif [ -e "$SRC_REAL/$b" ] || { [ -e "$P_STATE/$b" ] && cmp -s "$s" "$P_STATE/$b"; }; then
        P_STAGE_RM+=("$b")
      else
        P_STATUS="fail: '$s' has no source and no placed copy; left in place for inspection"
        return
      fi
    done
  fi
}

work_count() {
  echo $(( ${#P_FP[@]} + ${#P_AR[@]} + ${#P_INPLACE[@]} ))
}

print_plan() {
  local name="$1" f
  if [ -n "$P_STATUS" ]; then
    echo "  $name: $P_STATUS"
    return
  fi
  local staging="$P_STATE/$MIGRATE_STAGING_NAME"
  if [ "$(work_count)" -eq 0 ]; then
    if [ -d "$staging" ]; then
      echo "  $name: finish an interrupted run (remove '$staging')"
    elif [ "$(archive_count "$P_STATE")" -gt 0 ]; then
      echo "  $name: already migrated ('$P_STATE')"
    else
      echo "  $name: no archives to migrate"
    fi
  else
    echo "  $name: move $(( ${#P_FP[@]} + ${#P_AR[@]} )) file(s) from '$SRC_REAL' to '$P_STATE'"
    for f in ${P_AR+"${P_AR[@]}"} ${P_FP+"${P_FP[@]}"}; do echo "    move    $f"; done
    for f in ${P_INPLACE+"${P_INPLACE[@]}"}; do echo "    unlink  $f (already in place)"; done
    [ -d "$staging" ] && echo "    resume  an interrupted run (staging '$staging')"
  fi
  [ -d "$P_STATE" ] || echo "    create  '$P_STATE'"
  for f in ${P_SUSPECT+"${P_SUSPECT[@]}"}; do echo "    left in place  $f"; done
  for f in ${P_PEERS+"${P_PEERS[@]}"}; do
    echo "    peer    $f holds the other side: run 'vera migrate-state' on $f too"
  done
}

# Test-only fault injection: VERA_MIGRATE_TEST_ABORT=<phase>:<n> exits
# abruptly after the n-th operation of that phase (copy|rename|unlink),
# standing in for a crash or power loss. No effect when unset.
ABORT_COUNT=0
maybe_abort() {
  [ -n "${VERA_MIGRATE_TEST_ABORT:-}" ] || return 0
  local phase="${VERA_MIGRATE_TEST_ABORT%%:*}" n="${VERA_MIGRATE_TEST_ABORT##*:}"
  [ "$phase" = "$1" ] || return 0
  ABORT_COUNT=$((ABORT_COUNT + 1))
  if [ "$ABORT_COUNT" -ge "$n" ]; then
    echo "[TEST] aborting after $1 #$ABORT_COUNT" >&2
    exit 137
  fi
}

# Run the move for the container planned last. Returns non-zero on a
# verification failure; sets M_OUTCOME.
migrate_container() {
  local name="$1" f
  local staging="$P_STATE/$MIGRATE_STAGING_NAME"
  local verify=true
  [ "$DEBUG_LEVEL" -ge 2 ] && verify=false

  if [ ! -d "$P_STATE" ]; then
    info_msg "Creating unison state directory: $P_STATE"
    run_cmd_with_optional_sudo false mkdir -p "$P_STATE"
  fi

  local to_move=(${P_FP+"${P_FP[@]}"} ${P_AR+"${P_AR[@]}"})
  if [ "$(work_count)" -eq 0 ] && [ ! -d "$staging" ]; then
    if [ "$(archive_count "$P_STATE")" -gt 0 ]; then
      M_OUTCOME="already migrated"
    else
      M_OUTCOME="nothing to migrate"
    fi
    return 0
  fi

  # 1. Stage and verify. The staging directory's existence is what holds
  #    `vera sync` off this container until the run completes.
  run_cmd_with_optional_sudo false mkdir -p "$staging"
  for f in ${P_STAGE_RM+"${P_STAGE_RM[@]}"}; do
    run_cmd_with_optional_sudo false rm -f "$staging/$f"
  done
  for f in ${to_move+"${to_move[@]}"}; do
    if [ -e "$staging/$f" ] && cmp -s "$staging/$f" "$SRC_REAL/$f"; then
      continue
    fi
    run_cmd_with_optional_sudo false cp -p "$SRC_REAL/$f" "$staging/$f"
    if [ "$verify" = true ] && ! cmp -s "$SRC_REAL/$f" "$staging/$f"; then
      M_OUTCOME="fail: staged copy of $f does not match its source; nothing moved"
      return 1
    fi
    maybe_abort copy
  done

  # 2. Rename into place, fp* before ar*: the state directory counts as
  #    relocated once it holds an ar*, and an fp* is only a cache. Signals
  #    are held off so an ordinary interrupt cannot split a pair; a crash
  #    still can, which is what the staging guard in `vera sync` is for.
  trap '' INT TERM HUP
  for f in ${to_move+"${to_move[@]}"}; do
    run_cmd_with_optional_sudo false mv "$staging/$f" "$P_STATE/$f"
    maybe_abort rename
  done
  trap - INT TERM HUP
  if [ "$verify" = true ]; then
    for f in ${to_move+"${to_move[@]}"}; do
      if ! cmp -s "$SRC_REAL/$f" "$P_STATE/$f"; then
        M_OUTCOME="fail: placed $f does not match its source; sources kept, staging kept"
        return 1
      fi
    done
  fi

  # 3. Unlink the sources, fp* before ar*: an ar* is how a re-run finds its
  #    fp*, so it goes last.
  local unlink_list=() u
  for u in ${P_INPLACE+"${P_INPLACE[@]}"} ${to_move+"${to_move[@]}"}; do
    [[ "$u" == fp* ]] && unlink_list+=("$u")
  done
  for u in ${P_INPLACE+"${P_INPLACE[@]}"} ${to_move+"${to_move[@]}"}; do
    [[ "$u" == ar* ]] && unlink_list+=("$u")
  done
  for f in ${unlink_list+"${unlink_list[@]}"}; do
    run_cmd_with_optional_sudo false rm -f "$SRC_REAL/$f"
    maybe_abort unlink
  done

  # 4. Done: remove the staging directory, which releases `vera sync`.
  run_cmd_with_optional_sudo false rmdir "$staging"

  local n=${#to_move[@]}
  if [ "$n" -gt 0 ]; then
    M_OUTCOME="migrated ($n file(s))"
  else
    M_OUTCOME="migrated (finished an interrupted run)"
  fi
  MOVED_ANY=true
  return 0
}

#############################################################################
# Plan everything, show it, then act per container.
#############################################################################
echo "Plaintext unison directory: $SRC_DIR"
echo "Plan:"
for name in "${SELECTED[@]}"; do
  plan_container "$name"
  print_plan "$name"
done
for f in ${UNKNOWN_AR+"${UNKNOWN_AR[@]}"}; do
  echo "  left in place  $f: header not recognized as a unison archive"
done
echo

OUT_NAMES=(); OUT_STATUS=()
ANY_FAILED=false
MOVED_ANY=false
PEER_NOTES=()

for name in "${SELECTED[@]}"; do
  plan_container "$name"
  for p in ${P_PEERS+"${P_PEERS[@]}"}; do
    PEER_NOTES+=("$p holds the other side of '$name': run 'vera migrate-state' on $p")
  done
  if [ -n "$P_STATUS" ]; then
    OUT_NAMES+=("$name"); OUT_STATUS+=("$P_STATUS")
    [[ "$P_STATUS" == fail* ]] && ANY_FAILED=true
    continue
  fi
  n=$(( ${#P_FP[@]} + ${#P_AR[@]} ))
  if [ "$DRY_RUN" = true ]; then
    OUT_NAMES+=("$name"); OUT_STATUS+=("dry-run ($n file(s) would move)")
    continue
  fi
  if [ "$(work_count)" -gt 0 ] && [ "$ASSUME_YES" != true ]; then
    ans=""
    read -r -p "Migrate '$name' ($n file(s))? [y/N] " ans || ans=""
    case "$ans" in
      [yY]|[yY][eE][sS]) ;;
      *)
        OUT_NAMES+=("$name"); OUT_STATUS+=("skipped: declined")
        continue ;;
    esac
  fi
  M_OUTCOME=""
  migrate_container "$name" || ANY_FAILED=true
  OUT_NAMES+=("$name"); OUT_STATUS+=("$M_OUTCOME")
done

echo
echo "Per-container outcomes:"
maxlen=0
for st in "${OUT_STATUS[@]}"; do
  [ "${#st}" -gt "$maxlen" ] && maxlen=${#st}
done
for i in "${!OUT_NAMES[@]}"; do
  printf '  %-*s  %s\n' "$maxlen" "${OUT_STATUS[i]}" "${OUT_NAMES[i]}"
done

if [ ${#PEER_NOTES[@]} -gt 0 ]; then
  echo
  echo "Peers still to migrate:"
  for p in "${PEER_NOTES[@]}"; do echo "  $p"; done
fi

if [ "$MOVED_ANY" = true ] || [ "$DRY_RUN" = true ]; then
  echo
  echo "Residue: the moved archives are unlinked from '$SRC_DIR', not overwritten."
  echo "macOS local APFS snapshots keep the old plaintext for about 24 hours. Wait"
  echo "for them to rotate, or list them with 'tmutil listlocalsnapshots /' and"
  echo "remove them with 'sudo tmutil deletelocalsnapshots <timestamp>' (this gives"
  echo "up the local undo window). Time Machine backups follow their own retention."
fi

[ "$ANY_FAILED" = true ] && exit 1
exit 0
