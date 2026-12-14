#!/usr/bin/env bash
#
# create_veracrypt.sh
#
# Purpose:
#   Creates a VeraCrypt container of specified size, mounts it,
#   initializes a directory, then unmounts.
#
#   With --from <path>: measures a local directory tree, creates a
#   container sized to hold it, copies the tree in with ditto, verifies the
#   copy, and leaves the container mounted and linked at ~/<name>.
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} -s <size> [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run] [-h] <container_name>"
  echo "       ${VERA_PROG:-$0} --from <path> [-s <size>] [--replace] [--checksum] [-v <dir>] [-m <dir>] [--stdin] [--debug|--dry-run] [<container_name>]"
  echo "       ${VERA_PROG:-$0} --vault [-s <size>] [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run]"
  echo "  -s <size>          Container size (e.g., 10M, 1G); with --vault, default 256M;"
  echo "                     with --from, optional and refused when smaller than the"
  echo "                     size the tree needs"
  echo "  --from <path>      Make the container from a local directory tree: measure"
  echo "                     it, create a container sized to hold it (the larger of"
  echo "                     need x 1.25 and need + 64M), copy the tree in with ditto,"
  echo "                     verify the copy, and leave the container mounted and"
  echo "                     linked at ~/<name>. container_name defaults to the"
  echo "                     tree's last path component. The tree is never changed"
  echo "                     unless --replace is given. Refused before anything is"
  echo "                     created when the tree holds FIFOs, sockets, devices,"
  echo "                     unreadable entries or files whose ACL denies delete,"
  echo "                     or when there is not enough free space."
  echo "  --replace          With --from, when the tree is ~/<name> itself: after the"
  echo "                     copy is verified, rename it to ~/<name>.pre-vera and put"
  echo "                     the container's link in its place. Nothing is deleted."
  echo "  --checksum         With --from, also compare every file's content"
  echo "  --vault            Create this node's state vault, the container named"
  echo "                     'vera-state' that holds the unison state of plain"
  echo "                     (-d) directories. Takes no container_name; the name"
  echo "                     is reserved and cannot be used without --vault."
  echo "  -v <dir>           Volume directory (default: volume)"
  echo "  -m <dir>           Mount directory (default: mount)"
  echo "  --stdin            Read the container password from stdin (one line)"
  echo "                     instead of prompting; forwarded to veracrypt via"
  echo "                     --stdin so it never appears in 'ps' or debug output."
  echo "                     \$VERA_PASSWORD is an env fallback. Default: prompt."
  echo "  --debug            Print each command, then run it"
  echo "  --dry-run          Print each command, do not run it (not with --debug);"
  echo "                     with --from, measure the tree and print the sizes and"
  echo "                     the plan without changing anything"
  echo "  -h                 Show this help and exit"
  echo "  container_name     filename of veracrypt container to create"
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} -s 5G personal"
  echo "  ${VERA_PROG:-$0} --from ~/projects/notes"
  echo "  ${VERA_PROG:-$0} --from ~/notes --replace"
  echo "  ${VERA_PROG:-$0} --vault"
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

VERSION="v3.3.0"

# Default variables
VOLUME_DIR="volume"
MOUNT_DIR="mount"
SIZE=""
DEBUG_LEVEL=0
QUIET_MODE=false

# Forms of the cross-machine create grammar this version does not build. Refused
# by name so they are never misparsed as a path or a container name.
refuse_not_yet() {
  error_msg "vera create $1 is not supported yet."
  exit 1
}

# strip the long-form flags before getopts (which only handles
# short options); v3.0.0 adds --debug / --dry-run. USE_STDIN drives non-interactive password passthrough.
# v3.3.0 adds --from <path> (also --from=<path>), --replace and --checksum.
USE_STDIN=false
VAULT_MODE=false
FROM_GIVEN=false
FROM_SRC=""
REPLACE=false
CHECKSUM=false
_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --stdin) USE_STDIN=true ;;
    --vault) VAULT_MODE=true ;;
    --debug|--debug=*|--dry-run|--dry-run=*) set_debug_flag "$1" ;;
    --from)
      if [ $# -lt 2 ]; then
        error_msg "--from needs a path."
        exit 1
      fi
      FROM_GIVEN=true; FROM_SRC="$2"; shift ;;
    --from=*) FROM_GIVEN=true; FROM_SRC="${1#--from=}" ;;
    --replace) REPLACE=true ;;
    --checksum) CHECKSUM=true ;;
    --clone|--clone=*) refuse_not_yet "--clone <container>" ;;
    --on|--on=*) refuse_not_yet "--on <target>" ;;
    --) _args+=("$@"); break ;;
    *) _args+=("$1") ;;
  esac
  shift
done
set -- ${_args+"${_args[@]}"}

# Parse arguments
[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts "hs:v:m:DE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    s) SIZE="$OPTARG" ;;
    v) VOLUME_DIR="$OPTARG" ;;
    m) MOUNT_DIR="$OPTARG" ;;
    D|E) refuse_removed_debug_flag "$opt" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

CONTAINER_NAME="${1:-}"

if [ "$FROM_GIVEN" = false ]; then
  if [ "$REPLACE" = true ] || [ "$CHECKSUM" = true ]; then
    error_msg "--replace and --checksum apply only with --from <path>."
    exit 1
  fi
elif [ "$VAULT_MODE" = true ]; then
  error_msg "--from cannot be combined with --vault: the state vault is created empty."
  exit 1
fi

# The vault is created only through --vault, under its fixed
# name, so an ordinary container can never take the reserved name.
if [ "$VAULT_MODE" = true ]; then
  if [ -n "$CONTAINER_NAME" ]; then
    error_msg "--vault takes no container name: the state vault is always named '$VAULT_NAME'."
    exit 1
  fi
  CONTAINER_NAME="$VAULT_NAME"
  SIZE="${SIZE:-256M}"
elif [ "$FROM_GIVEN" = false ] && is_vault_name "${CONTAINER_NAME%.*}"; then
  error_msg "'$CONTAINER_NAME' is reserved for the state vault. Create it with: ${VERA_PROG:-$0} --vault"
  exit 1
fi

BASE_DIR="$HOME"
VOLUME_PATH="$BASE_DIR/$VOLUME_DIR"
MOUNT_PATH="$BASE_DIR/$MOUNT_DIR"

# ---------------------------------------------------------------------------
# --from prechecks. Everything that can refuse runs here, before
# anything is created; --dry-run stops at the end of this block.
# ---------------------------------------------------------------------------

# Free bytes on the filesystem holding <path> (or its nearest existing
# ancestor, when <path> does not exist yet).
free_bytes_at() {
  local p="$1"
  while [ ! -e "$p" ] && [ "$p" != "/" ]; do
    p=$(dirname "$p")
  done
  df -k -P "$p" 2>/dev/null | awk 'NR == 2 { printf "%.0f\n", $4 * 1024 }'
}

# Bytes as M with one decimal, for reports.
fmt_mb() {
  awk -v b="$1" 'BEGIN { printf "%.1fM", b / 1048576 }'
}

# veracrypt writes 256K of headers beyond the volume (measured on real containers).
VC_HEADER_BYTES=262144

if [ "$FROM_GIVEN" = true ]; then
  # host:name, unless a local path of that spelling exists.
  if [ ! -e "$FROM_SRC" ] && [[ "$FROM_SRC" == ?*:* ]] && [[ "${FROM_SRC%%:*}" != */* ]]; then
    refuse_not_yet "--from <host>:<name>"
  fi
  if [ ! -d "$FROM_SRC" ] || [ ! -r "$FROM_SRC" ] || [ ! -x "$FROM_SRC" ]; then
    error_msg "--from: '$FROM_SRC' is not a readable directory."
    exit 1
  fi
  SRC_P=$(cd "$FROM_SRC" && pwd -P) || exit 1

  # The tree must not hold vera's own container files or mount points.
  for _d in "$VOLUME_PATH" "$MOUNT_PATH"; do
    [ -d "$_d" ] || continue
    _dp=$(cd "$_d" && pwd -P) || continue
    case "$_dp/" in
      "$SRC_P/"*)
        error_msg "--from: '$FROM_SRC' contains '$_d'; a container cannot hold vera's own containers or mount points."
        exit 1 ;;
    esac
  done

  # Name: the tree's last component unless given.
  if [ -z "$CONTAINER_NAME" ]; then
    _n="$FROM_SRC"
    while [ "${_n%/}" != "$_n" ] && [ "$_n" != "/" ]; do _n="${_n%/}"; done
    CONTAINER_NAME=$(basename "$_n")
    case "$CONTAINER_NAME" in
      .|..|/) CONTAINER_NAME=$(basename "$SRC_P") ;;
    esac
  fi
  case "$CONTAINER_NAME" in
    ''|/|-*|*/*|*[[:space:]]*|*.*)
      error_msg "'$CONTAINER_NAME' cannot be a container name: it must not be empty, start with '-', or contain '/', '.' or whitespace. Give a name after the options."
      exit 1 ;;
  esac
  if is_vault_name "$CONTAINER_NAME"; then
    error_msg "'$CONTAINER_NAME' is reserved for the state vault."
    exit 1
  fi
  for _f in "$VOLUME_PATH"/*; do
    [ -e "$_f" ] || continue
    _b=$(basename "$_f")
    if [ "${_b%.*}" = "$CONTAINER_NAME" ]; then
      error_msg "A container named '$CONTAINER_NAME' already exists: '$_f'."
      exit 1
    fi
  done
  if [ -d "$MOUNT_PATH/$CONTAINER_NAME" ] && [ -n "$(ls -A "$MOUNT_PATH/$CONTAINER_NAME" 2>/dev/null)" ]; then
    error_msg "'$MOUNT_PATH/$CONTAINER_NAME' exists and is not empty."
    exit 1
  fi

  # ~/<name> is where the link goes.
  LINK_PATH="$BASE_DIR/$CONTAINER_NAME"
  ASIDE_PATH="$LINK_PATH.pre-vera"
  LINK_IS_SRC=false
  if [ -d "$LINK_PATH" ] && [ ! -L "$LINK_PATH" ] && [ "$(cd "$LINK_PATH" && pwd -P)" = "$SRC_P" ]; then
    LINK_IS_SRC=true
  fi
  if [ "$REPLACE" = true ]; then
    if [ "$LINK_IS_SRC" = false ]; then
      error_msg "--replace applies only when the tree is '$LINK_PATH' itself (a plain directory)."
      exit 1
    fi
    if [ -e "$ASIDE_PATH" ] || [ -L "$ASIDE_PATH" ]; then
      error_msg "--replace would rename the tree to '$ASIDE_PATH', which already exists."
      exit 1
    fi
  elif [ -e "$LINK_PATH" ] || [ -L "$LINK_PATH" ]; then
    if [ "$LINK_IS_SRC" = true ]; then
      error_msg "'$LINK_PATH' is the tree itself, so the container's link has nowhere to go. Add --replace to rename the tree to '$ASIDE_PATH' once the copy is verified, or give another container name."
    else
      error_msg "'$LINK_PATH' is already in use; the container's link needs that name. Give another container name."
    fi
    exit 1
  fi

  # Entries a ditto copy cannot carry (it blocks forever on a FIFO).
  info_msg "Checking '$FROM_SRC' for entries a copy cannot carry..."
  _scan=$(vera_tree_prescan "$SRC_P")
  case $? in
    0) ;;
    1)
      error_msg "--from: '$FROM_SRC' holds entries the copy cannot carry; nothing was created. Remove or move them, then run again:"
      printf '%s\n' "$_scan" | sed 's/^/  /' >&2
      exit 1 ;;
    *) exit 1 ;;
  esac

  info_msg "Measuring '$FROM_SRC'..."
  _m=$(vera_tree_measure "$SRC_P") || exit 1
  read -r NEED DATA ENTRIES XATTR <<EOM
$_m
EOM
  RULE_MB=$(vera_size_for_need "$NEED")
  RULE_BYTES=$(( RULE_MB * 1048576 ))
  if [ -n "$SIZE" ]; then
    SIZE_BYTES=$(vera_size_bytes "$SIZE") || {
      error_msg "-s '$SIZE' is not a size (a whole number with an optional K, M, G or T)."
      exit 1
    }
    SIZE_NOTE="-s"
  else
    SIZE="${RULE_MB}M"
    SIZE_BYTES=$RULE_BYTES
    SIZE_NOTE="the larger of need x 1.25 and need + 64M"
  fi
  NEED_FREE=$(( SIZE_BYTES + VC_HEADER_BYTES ))
  FREE=$(free_bytes_at "$VOLUME_PATH")
  FREE=${FREE:-0}

  echo "Source:          $FROM_SRC"
  echo "Entries:         $ENTRIES"
  echo "Data:            $(fmt_mb "$DATA") (apparent size, 4K blocks, hard links once)"
  echo "Xattrs:          $(fmt_mb "$XATTR")"
  echo "Need:            $(fmt_mb "$NEED") ($NEED bytes)"
  echo "Container size:  $SIZE ($SIZE_NOTE)"
  if [ "$FREE" -ge "$NEED_FREE" ]; then
    echo "Free space:      $(fmt_mb "$FREE") at '$VOLUME_PATH', enough"
  else
    echo "Free space:      $(fmt_mb "$FREE") at '$VOLUME_PATH', NOT enough (needs $(fmt_mb "$NEED_FREE"))"
  fi

  if [ "$SIZE_BYTES" -lt "$RULE_BYTES" ]; then
    error_msg "-s $SIZE is smaller than this tree needs (${RULE_MB}M). Leave -s out, or give at least ${RULE_MB}M."
    exit 1
  fi
  if [ "$FREE" -lt "$NEED_FREE" ]; then
    error_msg "Not enough free space for a $SIZE container at '$VOLUME_PATH'; nothing was created."
    exit 1
  fi

  MOUNT_POINT="$MOUNT_PATH/$CONTAINER_NAME"
  TOP_DIR="$MOUNT_POINT/$CONTAINER_NAME"
  _verify="type, size, mode, flags, mtime, link targets, hard links, xattrs, ACLs"
  [ "$CHECKSUM" = true ] && _verify="$_verify, content"
  echo "Plan:"
  echo "  create   $VOLUME_PATH/$CONTAINER_NAME ($SIZE, HFS+)"
  echo "  mount    $MOUNT_POINT"
  echo "  copy     $FROM_SRC -> $TOP_DIR (ditto, complete)"
  echo "  verify   $_verify"
  if [ "$REPLACE" = true ]; then
    echo "  rename   $LINK_PATH -> $ASIDE_PATH"
  fi
  echo "  link     $LINK_PATH -> $TOP_DIR"
  echo "  leave the container mounted"

  if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
    echo "Dry run: nothing was changed."
    exit 0
  fi
fi

if [ -z "$SIZE" ] || [ -z "$CONTAINER_NAME" ]; then
  usage >&2
  exit 1
fi

# resolve a non-interactive password source (--stdin or $VERA_PASSWORD).
# When active, the same password is reused for the create and the brief init
# mount, forwarded via veracrypt's --stdin. When inactive, VERA_PW is empty and
# STDIN_FLAG is unset, so veracrypt prompts exactly as before.
NONINT_PW=false
VERA_PW=""
# Arrays, not strings -- these expand into an argv list rather than
# being word-split by a shell.
STDIN_FLAG=()
CREATE_NONINT_FLAGS=()
if [ "$USE_STDIN" = true ] || [ -n "${VERA_PASSWORD:-}" ]; then
  NONINT_PW=true
  VERA_PW="$(read_noninteractive_password "$USE_STDIN")"
  # veracrypt rejects --stdin unless --non-interactive is also set (true for
  # both --create and --mount), so the two always travel together.
  STDIN_FLAG=(--stdin --non-interactive)
  # --random-source feeds entropy (no interactive collection); --no-size-check
  # keeps tiny (test) containers from being rejected against free-space
  # heuristics.
  CREATE_NONINT_FLAGS=(--stdin --non-interactive --random-source=/dev/urandom --no-size-check)
fi

# 2. Create volume and mount directory if needed

CONTAINER_PATH="$VOLUME_PATH/$CONTAINER_NAME"
MOUNT_POINT="$MOUNT_PATH/$CONTAINER_NAME"

if [ "$VAULT_MODE" = true ]; then
  for _f in "$VOLUME_PATH"/*; do
    [ -f "$_f" ] || continue
    _b="$(basename "$_f")"
    if is_vault_name "${_b%.*}"; then
      error_msg "This node already has a state vault: '$_f'."
      exit 1
    fi
  done
fi

if [ ! -d "$VOLUME_PATH" ]; then
  info_msg "Creating volume directory '$VOLUME_PATH'..."
  run_cmd_with_optional_sudo false mkdir -p "$VOLUME_PATH"
fi

if [ ! -d "$MOUNT_PATH" ]; then
  info_msg "Creating mount directory '$MOUNT_PATH'..."
  run_cmd_with_optional_sudo false mkdir -p "$MOUNT_PATH"
fi

vc_create() {
  if [ "$NONINT_PW" = true ]; then
    printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo false \
      veracrypt --text ${CREATE_NONINT_FLAGS+"${CREATE_NONINT_FLAGS[@]}"} --create "$CONTAINER_PATH" --size "$SIZE" \
        --encryption AES --hash sha512 --filesystem hfs+ \
        --volume-type=normal --pim=0 --keyfiles=
  else
    run_cmd_with_optional_sudo false \
      veracrypt --text --create "$CONTAINER_PATH" --size "$SIZE" \
        --encryption AES --hash sha512 --filesystem hfs+ \
        --volume-type=normal --pim=0 --keyfiles=
  fi
}

vc_mount() {
  if [ "$NONINT_PW" = true ]; then
    printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo true \
      veracrypt --text ${STDIN_FLAG+"${STDIN_FLAG[@]}"} --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  else
    run_cmd_with_optional_sudo true \
      veracrypt --text --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  fi
}

# ---------------------------------------------------------------------------
# --from failure path: dismount, leave the container file, name the
# remedy. The source tree is never touched before verification, and a
# --replace rename that cannot be completed is undone before this runs.
# ---------------------------------------------------------------------------
FROM_MOUNTED=false
from_fail() {
  trap - INT TERM HUP
  [ -n "${1:-}" ] && error_msg "$1"
  if [ "$FROM_MOUNTED" = true ]; then
    info_msg "Dismounting '$MOUNT_POINT'..."
    if ! run_cmd_with_optional_sudo true veracrypt --text --dismount "$MOUNT_POINT"; then
      warn_msg "Could not dismount '$MOUNT_POINT'; dismount it with: vera unmount"
    fi
  fi
  if [ -e "$CONTAINER_PATH" ]; then
    error_msg "The new container was left at '$CONTAINER_PATH', not linked. Remove it with: vera delete $CONTAINER_NAME"
  fi
  error_msg "The source tree '$FROM_SRC' was not changed."
  exit 1
}

if [ "$FROM_GIVEN" = true ]; then
  trap 'echo; from_fail "Interrupted."' INT TERM HUP
fi

# 3. Create Veracrypt container and mount it at mount point
info_msg "Creating VeraCrypt container '$CONTAINER_NAME' (size: $SIZE)"
if ! vc_create && [ "$FROM_GIVEN" = true ]; then
  from_fail "veracrypt could not create '$CONTAINER_PATH'."
fi

info_msg "Mounting container at '$MOUNT_POINT'..."
run_cmd_with_optional_sudo false mkdir -p "$MOUNT_POINT"
if vc_mount; then
  FROM_MOUNTED=true
elif [ "$FROM_GIVEN" = true ]; then
  from_fail "veracrypt could not mount '$CONTAINER_PATH' at '$MOUNT_POINT'."
fi

# 4. Create a top-level dir inside the container
TOP_DIR="$MOUNT_POINT/$CONTAINER_NAME"
info_msg "Creating top-level directory: $TOP_DIR"
run_cmd_with_optional_sudo false mkdir -p "$TOP_DIR"

# 4b. Create the unison state directory as a SIBLING of the top-level dir
# (the internal-sibling layout). The top-level dir is the replica root vera-sync hands unison, so a
# sibling is inside the encrypted filesystem but above the replica -- unison
# never traverses it, which is what makes containment structural rather than
# an ignore. Creating it here means a new container is correct by
# construction: `vera sync` adopts the relocated placement for any container
# whose state directory exists, so nothing further is needed for this one.
STATE_DIR="$MOUNT_POINT/.unison"
info_msg "Creating unison state directory: $STATE_DIR"
run_cmd_with_optional_sudo false mkdir -p "$STATE_DIR"

if [ "$FROM_GIVEN" = true ]; then
  # A source container's .unison is a sibling of its root and is not
  # carried, so the new container starts with no sync history.
  [ -d "$TOP_DIR" ] || from_fail "'$TOP_DIR' was not created."
  _in=$(free_bytes_at "$TOP_DIR")
  if [ "${_in:-0}" -lt "$NEED" ]; then
    from_fail "The new container has $(fmt_mb "${_in:-0}") free, less than the $(fmt_mb "$NEED") the tree needs."
  fi

  info_msg "Copying '$FROM_SRC' into '$TOP_DIR'..."
  vera_tree_fill "$SRC_P" "$TOP_DIR" || from_fail "The copy did not finish."

  info_msg "Verifying the copy..."
  _vargs=()
  [ "$CHECKSUM" = true ] && _vargs+=(--checksum)
  # The verify's work files hold the tree's names: keep them inside the
  # container, beside .unison and outside the root.
  _report=$(vera_tree_verify ${_vargs+"${_vargs[@]}"} --work "$MOUNT_POINT" "$SRC_P" "$TOP_DIR")
  _vrc=$?
  if [ "$_vrc" -eq 1 ]; then
    error_msg "The copy does not match '$FROM_SRC':"
    printf '%s\n' "$_report" | awk -F'\t' '$1 != "not-carried"' | head -50 | sed 's/^/  /' >&2
    from_fail ""
  elif [ "$_vrc" -ne 0 ]; then
    from_fail "The copy could not be verified."
  fi
  _nc=$(printf '%s\n' "$_report" | awk -F'\t' '$1 == "not-carried"')
  if [ -n "$_nc" ]; then
    warn_msg "Not carried by the copy (the container's filesystem cannot hold them):"
    printf '%s\n' "$_nc" | sed 's/^not-carried	/  /' >&2
  fi

  if [ "$REPLACE" = true ]; then
    info_msg "Renaming '$LINK_PATH' to '$ASIDE_PATH'..."
    run_cmd_with_optional_sudo false mv "$LINK_PATH" "$ASIDE_PATH" ||
      from_fail "Could not rename '$LINK_PATH'."
  fi
  info_msg "Creating symbolic link: $LINK_PATH -> $TOP_DIR"
  if ! run_cmd_with_optional_sudo false ln -s "$TOP_DIR" "$LINK_PATH"; then
    if [ "$REPLACE" = true ]; then
      mv "$ASIDE_PATH" "$LINK_PATH" || {
        error_msg "Could not rename '$ASIDE_PATH' back to '$LINK_PATH'; the tree is at '$ASIDE_PATH'."
      }
    fi
    from_fail "Could not create the link '$LINK_PATH'."
  fi
  trap - INT TERM HUP

  info_msg "Container '$CONTAINER_NAME' created from '$FROM_SRC': mounted at '$MOUNT_POINT', linked at '$LINK_PATH'."
  if [ "$REPLACE" = true ]; then
    info_msg "The original tree is at '$ASIDE_PATH'; remove it yourself once you are satisfied."
  fi
  info_msg "The container starts with no sync history: any pairing the tree had does not carry over."
  exit 0
fi

# 5. Unmount
info_msg "Unmounting container..."
run_cmd_with_optional_sudo true veracrypt --text --dismount "$MOUNT_POINT"

info_msg "Container '$CONTAINER_NAME' created and unmounted successfully."
