#!/usr/bin/env bash
#
# clean_state.sh
#
# Purpose:
#   `vera clean`. Removes vera's own plaintext residue: unison
#   state that unison will never read again. Residue is classified by
#   exactly that question, and only the "never read again" class is ever
#   deleted without the operator naming it.
#
# Classes:
#   dead           -- never read again; deleted after one confirmation:
#                     the dormant unison directory (the macOS Library
#                     fallback while ~/.unison exists), unison.log* in
#                     $HOME and in the unison directories in use, ar*/fp*/sc*
#                     whose LOCAL root (from the archive header) is provably
#                     gone, fp*/sc* with no matching ar*, stale lk*, and the
#                     pre-v3.0.0 sync records in ~/.vera-sync.
#   live           -- unison still uses it, or vera cannot tell it does not
#                     (a root on an unmounted container, a detached volume,
#                     or cloud storage); never deleted. A plain side's
#                     archive (pure `-d` pair, plain side of a hybrid pair)
#                     moves into the state vault when the vault is
#                     mounted -- through `vera migrate-state --vault-only`,
#                     so the move, and which archives count as a plain
#                     side's (plain_side_archive), are migrate-state's own,
#                     and `vera sync` places that side in the vault from then
#                     on (plain_side_placement). No vault: left in place,
#                     with the vault-creation command named.
#   not synced in STALE_DAYS+ days -- the archive has not been written for
#                     STALE_DAYS. A heuristic recomputed from mtime on every
#                     run and never persisted: vera cannot tell whether the
#                     peer is gone, so the listing is a prompt to look, not
#                     evidence. Kept; retiring a pair is an operator judgement
#                     (--retire <hash>), a plain delete that records nothing,
#                     because a record would itself be residue outside the
#                     containers.
#   stray          -- unison state nothing vera reads: `.unison`
#                     dirs under $HOME other than the dirs in use and the
#                     dormant dir, and unison.log* below $HOME's top level
#                     outside them (stray_unison_state, one `find -xdev`
#                     walk). A deliberate non-vera unison setup looks the
#                     same, so these are report-only and never in the dead
#                     set; --retire-dir <path> deletes exactly the named
#                     paths, each of which must be listed in the same run.
#   report-only    -- outside vera's hands (local snapshots, Time Machine,
#                     VeraCrypt favourites) and archives whose header is not
#                     recognized; printed with the commands to act on them.
#
# Safety rules:
#   - Unison directories are resolved through find_unison_dir's cascade
#     (lib/common.sh), never hard-coded here.
#   - Archive roots are read from the plaintext header (archive_header_roots),
#     never `unison -showarchive` (it runs a real sync).
#   - A missing root is "dead" only when vera can rule out every reason it
#     could come back (container not mounted, volume detached, cloud storage
#     offline). Anything ambiguous is kept.
#   - Nothing is deleted while a unison process is running.
#   - --dry-run changes nothing; without --yes, one confirmation covers the
#     whole listed set and anything but y/yes changes nothing.
#   - --keep moves dead residue into <vault>/kept/<timestamp>/<original path>
#     instead of deleting it: copied, verified, then the original removed.
#     Outside the vault's state dir and internal dir, so unison never reads
#     it and vera never syncs it. Requires the vault mounted.
#

usage() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [--dry-run] [--yes] [--keep]
         [--retire <hash>... | --retire-dir <path>...] [-h|--help]
  Remove vera's own plaintext unison residue on this node. Lists every item,
  classified, then deletes only dead residue -- state unison will never read
  again -- after one confirmation. Live archives of plain (-d) directories
  are never deleted: with the state vault mounted they move into it (as
  'vera migrate-state' moves them), otherwise they stay and the vault
  command is named.

  --dry-run        List the classification and exit; change nothing.
  --yes            Do not prompt (unattended).
  --keep           Move dead (or --retire'd) residue into the state vault
                   (<vault>/kept/<timestamp>/) instead of deleting it.
                   Needs the vault mounted ('vera create --vault', 'vera mount').
  --retire <hash>  Delete exactly this archive (ar<hash>, with its fp<hash>
                   and sc<hash>) and nothing else; it must be listed as not
                   synced in ${STALE_DAYS_HELP}+ days. Repeatable; 'ar<hash>' is accepted too.
                   Only retire a pair whose peer is really gone: if the peer
                   syncs it again, unison starts over as a first sync.
  --retire-dir <path>
                   Delete exactly this stray unison state (a .unison dir or a
                   unison.log*) and nothing else; it must be listed as stray
                   in this run. Repeatable; not combined with --retire.
  -h, --help       Show this help and exit.

  Classes:
    dead              deleted: the dormant unison directory, unison.log*,
                      archives whose local root is gone, orphan fp*/sc*,
                      stale lk*, the old ~/.vera-sync sync records
    live              never deleted; a plain side's moves into the state vault
                      when it is mounted
    not synced in ${STALE_DAYS_HELP}+ days
                      kept; vera cannot tell whether the peer is gone --
                      a prompt to look, not evidence
    stray             report-only: .unison dirs under \$HOME other than the
                      ones in use, and unison.log* below \$HOME's top level;
                      nothing vera reads, but a non-vera unison setup looks
                      the same -- delete one with --retire-dir <path>
    report-only       outside vera's hands; printed with commands

Examples:
  ${VERA_PROG:-$0} --dry-run             # show what would be deleted; change nothing
  ${VERA_PROG:-$0}                       # delete dead residue after one confirmation
  ${VERA_PROG:-$0} --retire 0123abcd     # delete one archive whose peer is gone
  ${VERA_PROG:-$0} --retire-dir ~/home/.unison   # delete one listed stray dir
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

VERSION="v3.0.1"

# An archive not written for this many days is listed as not synced lately.
STALE_DAYS=90
STALE_DAYS_HELP=$STALE_DAYS

DRY_RUN=false
ASSUME_YES=false
KEEP=false
RETIRE=()
RETIRE_DIRS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --version) echo "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --yes)     ASSUME_YES=true; shift ;;
    --keep)    KEEP=true; shift ;;
    --retire)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        error_msg "--retire needs an archive hash."
        usage >&2; exit 1
      fi
      RETIRE+=("${2#ar}"); shift 2 ;;
    --retire-dir)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        error_msg "--retire-dir needs a path."
        usage >&2; exit 1
      fi
      RETIRE_DIRS+=("$2"); shift 2 ;;
    *) error_msg "Unknown argument '$1'."; usage >&2; exit 1 ;;
  esac
done

if [ ${#RETIRE[@]} -gt 0 ] && [ ${#RETIRE_DIRS[@]} -gt 0 ]; then
  error_msg "--retire and --retire-dir act on named items; use one per run."
  exit 1
fi

for h in ${RETIRE+"${RETIRE[@]}"}; do
  if ! [[ "$h" =~ ^[A-Za-z0-9]+$ ]]; then
    error_msg "--retire '$h' is not an archive hash."
    exit 1
  fi
done

HOME_REAL=$(cd -P "$HOME" 2>/dev/null && pwd -P) || HOME_REAL="$HOME"
NOW=$(date +%s)

file_mtime() { stat -f '%m' "$1" 2>/dev/null || stat -c '%Y' "$1" 2>/dev/null || echo 0; }
file_date()  { date -r "$(file_mtime "$1")" '+%Y-%m-%d' 2>/dev/null || date -d "@$(file_mtime "$1")" '+%Y-%m-%d' 2>/dev/null; }

# True when a unison process is running (or when that cannot be checked).
unison_running() {
  command -v pgrep >/dev/null 2>&1 || return 0
  pgrep -x unison >/dev/null 2>&1
}

# True when <dir> holds a container file named <name> (no extension or any).
container_file_in() {
  local dir="$1" name="$2" f
  [ -f "$dir/$name" ] && return 0
  for f in "$dir/$name".*; do [ -f "$f" ] && return 0; done
  return 1
}

# For a root that does not exist: print why it may come back and return 0,
# or return 1 when vera can rule that out (the root is provably gone).
root_may_return() {
  local root="$1" v leaf parent mdir base top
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
    "$HOME"/Library/CloudStorage/*|"$HOME_REAL"/Library/CloudStorage/*)
      echo "cloud storage may be offline"; return 0 ;;
  esac
  # Container-shaped root: <base>/<mount>/<name>/<name>. Its container is
  # known when the mount point, the $HOME/<name> link, or a container file
  # under <base>/volume or $HOME/volume exists.
  leaf=$(basename "$root"); parent=$(dirname "$root")
  if [ "$leaf" = "$(basename "$parent")" ]; then
    mdir=$(dirname "$parent"); base=$(dirname "$mdir")
    if [ -d "$parent" ] || [ -L "$HOME/$leaf" ] \
       || container_file_in "$base/volume" "$leaf" \
       || container_file_in "$HOME/volume" "$leaf"; then
      echo "container '$leaf' is not mounted"; return 0
    fi
  fi
  top="${root#/}"; top="/${top%%/*}"
  [ -d "$top" ] || { echo "$top is not present"; return 0; }
  return 1
}

# The local veracrypt mount points (last field of each listing line).
VC_MPS=()
while IFS= read -r _line; do
  # shellcheck disable=SC2086
  set -- $_line
  [ $# -ge 4 ] && VC_MPS+=("${!#}")
done < <(veracrypt --text --list 2>/dev/null)
set --

# The state vault and whether `vera migrate-state --vault-only`
# would move plain-side archives into it now. Its source is the default
# unison dir (find_unison_dir), so only archives there can move.
VSTAT=$(local_vault_status "$HOME" ${VC_MPS+"${VC_MPS[@]}"})
VAULT_STATE=""
VAULT_TAKES=false
VAULT_WHY=""
SRC_REAL=""
_src=$(find_unison_dir)
[ -n "$_src" ] && [ -d "$_src" ] && SRC_REAL=$(cd -P "$_src" && pwd -P)
case "$VSTAT" in
  absent)   VAULT_WHY="no state vault on this node: 'vera create --vault', then 'vera mount', then 'vera clean' again" ;;
  dangling) VAULT_WHY="the state vault is not mounted: 'vera mount', then 'vera clean' again" ;;
  mounted)
    VAULT_STATE=$(vault_state_dir "$HOME")
    [ -d "$VAULT_STATE" ] && VAULT_STATE=$(cd -P "$VAULT_STATE" && pwd -P)
    if migration_in_progress "$VAULT_NAME" "$HOME"; then
      VAULT_WHY="an interrupted 'vera migrate-state' into the state vault: run 'vera migrate-state' to finish it"
    elif [ -n "$SRC_REAL" ] && [ "$SRC_REAL" = "$VAULT_STATE" ]; then
      VAULT_WHY="\$UNISON already points into the state vault"
    else
      VAULT_TAKES=true
    fi ;;
esac

if [ "$KEEP" = true ] && [ "$VSTAT" != mounted ]; then
  error_msg "--keep moves dead residue into the state vault, and it is not mounted here ($VSTAT). Create it with 'vera create --vault' and mount it with 'vera mount', or run without --keep to delete dead residue."
  exit 1
fi

#############################################################################
# Inventory
#############################################################################
DORMANT=$(dormant_unison_dir)
IN_USE=()
while IFS= read -r d; do [ -n "$d" ] && IN_USE+=("$d"); done < <(unison_dirs_in_use)

RUNNING=false
unison_running && RUNNING=true

# Dead: parallel arrays of path and reason; DEAD_KIND is dir|file.
DEAD_PATH=(); DEAD_WHY=(); DEAD_KIND=()
LIVE=(); RETIRED=(); REPORT=()
# Plain-side archives `vera migrate-state --vault-only` will move (ar file
# paths in the default unison dir), shown in their own section.
TO_VAULT=()
# Stale and dead archives, for --retire lookup: "<dir>|<hash>", with the
# pair and last-written date in RETIRABLE_INFO at the same index.
RETIRABLE_INFO=()
RETIRABLE=()

add_dead() { DEAD_KIND+=("$1"); DEAD_PATH+=("$2"); DEAD_WHY+=("$3"); }

if [ -n "$DORMANT" ]; then
  n_files=$(find "$DORMANT" -type f 2>/dev/null | wc -l | tr -d ' ')
  n_ar=$(archive_count "$DORMANT")
  add_dead dir "$DORMANT" "dormant unison directory: unison never reads it while ~/.unison exists ($n_files file(s), $n_ar archive(s))"
fi

while IFS= read -r f; do
  [ -n "$f" ] && add_dead file "$f" "unison log"
done < <(stray_unison_logs)

# The pre-v3.0.0 sync records. Since v3.0.0 vera keeps one record per
# target inside the container (or the state vault) and never reads or writes
# this directory again; it names containers and their peers in plaintext.
LEGACY_RECORDS="$HOME/.vera-sync"
if [ -d "$LEGACY_RECORDS" ] && [ ! -L "$LEGACY_RECORDS" ]; then
  n_files=$(find "$LEGACY_RECORDS" -type f 2>/dev/null | wc -l | tr -d ' ')
  add_dead dir "$LEGACY_RECORDS" "pre-v3.0.0 sync records: vera no longer reads them; they name containers and peers in plaintext ($n_files file(s))"
fi

other_root() {  # <rh> <rp> <h1> <p1> <h2> <p2>
  if [ "$3" = "$1" ] && [ "$4" = "$2" ]; then echo "//$5/$6"; else echo "//$3/$4"; fi
}

for dir in ${IN_USE+"${IN_USE[@]}"}; do
  for f in "$dir"/ar*; do
    [ -f "$f" ] || continue
    b=$(basename "$f"); hash="${b#ar}"
    hdr=$(archive_header_roots "$f") || {
      REPORT+=("$f: header not recognized as a unison archive; left in place")
      continue
    }
    { IFS= read -r rh; IFS= read -r rp; IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2; } <<< "$hdr"
    peer=$(other_root "$rh" "$rp" "$h1" "$p1" "$h2" "$p2")
    when=$(file_date "$f")
    age=$(( (NOW - $(file_mtime "$f")) / 86400 ))
    if [ ! -e "$rp" ]; then
      if why=$(root_may_return "$rp"); then
        if [ "$age" -ge "$STALE_DAYS" ]; then
          RETIRED+=("$f  root $rp <-> $peer  last written $when ($age days; $why)")
          RETIRABLE+=("$dir|$hash"); RETIRABLE_INFO+=("$rp <-> $peer|$when")
        else
          LIVE+=("$f  root $rp <-> $peer  last written $when  (kept: $why)")
        fi
      else
        add_dead file "$f" "local root $rp no longer exists (pair: $peer)"
        RETIRABLE+=("$dir|$hash"); RETIRABLE_INFO+=("$rp <-> $peer|$when")
        for p in fp sc; do
          [ -f "$dir/$p$hash" ] && add_dead file "$dir/$p$hash" "travels with $b (local root gone)"
        done
      fi
      continue
    fi
    # Where this archive is headed. Plain side: the same rule as
    # migrate-state's vault pass (plain_side_archive), which does the move.
    plain=false; hint=""
    why=$(plain_side_archive "$rh" "$rp" "$h1" "$p1" "$h2" "$p2" ${VC_MPS+"${VC_MPS[@]}"})
    case $? in
      0) plain=true ;;
      1) hint="container root: 'vera migrate-state' moves it into the container" ;;
      *) hint="kept: same-host root $why is not present; it moves with its pair" ;;
    esac
    if [ "$plain" = true ]; then
      if [ "$dir" != "$SRC_REAL" ]; then
        hint="plain-directory root, outside the default unison dir ${SRC_REAL:-(none)}: left in place"
        plain=false
      elif [ "$VAULT_TAKES" != true ]; then
        hint="plain-directory root: stays in plaintext -- $VAULT_WHY"
        plain=false
      fi
    fi
    if [ "$plain" = true ]; then
      TO_VAULT+=("$f")
      if [ "$age" -ge "$STALE_DAYS" ]; then
        RETIRED+=("$f  root $rp <-> $peer  last written $when ($age days; moves into the state vault)")
        RETIRABLE+=("$dir|$hash"); RETIRABLE_INFO+=("$rp <-> $peer|$when")
      else
        LIVE+=("$f  root $rp <-> $peer  last written $when  (moves into the state vault)")
      fi
    elif [ "$age" -ge "$STALE_DAYS" ]; then
      RETIRED+=("$f  root $rp <-> $peer  last written $when ($age days)")
      RETIRABLE+=("$dir|$hash"); RETIRABLE_INFO+=("$rp <-> $peer|$when")
    else
      LIVE+=("$f  root $rp <-> $peer  last written $when  ($hint)")
    fi
  done
  for f in "$dir"/fp* "$dir"/sc*; do
    [ -f "$f" ] || continue
    b=$(basename "$f"); hash="${b#??}"
    [ -f "$dir/ar$hash" ] && continue
    if [ "$RUNNING" = true ]; then
      REPORT+=("$f: no matching ar$hash, but unison is running; left in place")
    else
      add_dead file "$f" "no matching ar$hash"
    fi
  done
  for f in "$dir"/lk*; do
    [ -f "$f" ] || continue
    if [ "$RUNNING" = true ]; then
      REPORT+=("$f: lock held while unison is running; left in place")
    else
      add_dead file "$f" "stale lock (no unison process running)"
    fi
  done
done

# Stray unison state: report-only, never dead. Parallel arrays of
# kind (dir|log) and resolved path.
STRAY_KIND=(); STRAY_PATH=()
while IFS= read -r _line; do
  [ -n "$_line" ] || continue
  STRAY_KIND+=("${_line%% *}"); STRAY_PATH+=("${_line#* }")
done < <(stray_unison_state)

# Print one stray item with its facts, indented. Args: kind path
print_stray() {
  local kind="$1" p="$2" first=true l
  echo "  $kind  $p"
  while IFS= read -r l; do
    if [ "$first" = true ]; then echo "        $l"; first=false
    else echo "        archive ${l#root }"; fi
  done < <(stray_path_summary "$p")
}

# Resolve a path the operator named: the directory part through cd -P, so a
# symlinked or relative spelling matches the walk's resolved form.
resolve_named_path() {
  local p="$1" d
  if [ -d "$p" ]; then
    (cd -P "$p" 2>/dev/null && pwd -P)
  elif [ -e "$p" ]; then
    d=$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s\n' "$d" "$(basename "$p")"
  else
    return 1
  fi
}

#############################################################################
# --retire-dir: every named path must be listed as stray in this run.
#############################################################################
RDIR_KIND=(); RDIR_PATH=()
if [ ${#RETIRE_DIRS[@]} -gt 0 ]; then
  bad=false
  for p in "${RETIRE_DIRS[@]}"; do
    if ! r=$(resolve_named_path "$p"); then
      error_msg "--retire-dir '$p' does not exist."
      bad=true; continue
    fi
    found=""
    for i in ${STRAY_PATH+"${!STRAY_PATH[@]}"}; do
      [ "${STRAY_PATH[i]}" = "$r" ] && { found=$i; break; }
    done
    if [ -z "$found" ]; then
      error_msg "--retire-dir '$p' is not listed as stray unison state in this run; refusing. Run 'vera clean --dry-run' for the list."
      bad=true; continue
    fi
    dup=false
    for q in ${RDIR_PATH+"${RDIR_PATH[@]}"}; do [ "$q" = "$r" ] && dup=true; done
    [ "$dup" = true ] && continue
    RDIR_KIND+=("${STRAY_KIND[found]}"); RDIR_PATH+=("$r")
  done
  [ "$bad" = true ] && exit 1
fi

#############################################################################
# --retire: resolve the named archives before anything else happens.
#############################################################################
RETIRE_FILES=(); RETIRE_PAIR=(); RETIRE_WHEN=(); RETIRE_AR=()
if [ ${#RETIRE[@]} -gt 0 ]; then
  bad=false
  for h in "${RETIRE[@]}"; do
    found=false
    for dir in ${IN_USE+"${IN_USE[@]}"}; do
      [ -f "$dir/ar$h" ] || continue
      found=true
      key="$dir|$h"
      ok=false; info=""
      for i in ${RETIRABLE+"${!RETIRABLE[@]}"}; do
        [ "${RETIRABLE[i]}" = "$key" ] && { ok=true; info="${RETIRABLE_INFO[i]}"; }
      done
      if [ "$ok" != true ]; then
        error_msg "ar$h in '$dir' was written within $STALE_DAYS days; refusing to retire it."
        bad=true; continue
      fi
      if [ -e "$dir/lk$h" ]; then
        error_msg "ar$h in '$dir' is locked ('$dir/lk$h'); refusing to retire it."
        bad=true; continue
      fi
      RETIRE_AR+=("$dir/ar$h"); RETIRE_PAIR+=("${info%|*}"); RETIRE_WHEN+=("${info##*|}")
      for p in ar fp sc; do
        [ -f "$dir/$p$h" ] && RETIRE_FILES+=("$dir/$p$h")
      done
    done
    if [ "$found" != true ]; then
      error_msg "No archive ar$h in the unison directories in use (${IN_USE[*]:-none})."
      bad=true
    fi
  done
  [ "$bad" = true ] && exit 1
fi

#############################################################################
# Report
#############################################################################
echo "Unison directories in use: ${IN_USE[*]:-none}"
[ -n "$DORMANT" ] && echo "Dormant unison directory:  $DORMANT"
echo

if [ ${#RETIRE[@]} -gt 0 ]; then
  echo "Retire (delete):"
  for i in "${!RETIRE_AR[@]}"; do
    echo "  ${RETIRE_AR[i]}"
    echo "      pair          ${RETIRE_PAIR[i]}"
    echo "      last written  ${RETIRE_WHEN[i]}"
  done
  echo "  files:"
  for f in "${RETIRE_FILES[@]}"; do echo "    $f"; done
  echo
  echo "WARNING: an archive's name is derived from the two roots of its pair. If"
  echo "that peer syncs this pair again, unison starts it as a first sync: files"
  echo "deleted on one side since the last sync come back, or the sync fails with"
  echo "\"inconsistent state\" if the peer still holds its half. vera cannot tell"
  echo "whether the peer is gone. Only retire a pair whose peer is really gone."
elif [ ${#RETIRE_DIRS[@]} -gt 0 ]; then
  if [ "$KEEP" = true ]; then
    echo "Retire stray unison state (moved into the state vault, --keep):"
  else
    echo "Retire stray unison state (delete):"
  fi
  for i in "${!RDIR_PATH[@]}"; do print_stray "${RDIR_KIND[i]}" "${RDIR_PATH[i]}"; done
  echo
  echo "vera never reads these, but a unison setup outside vera could: make sure"
  echo "nothing points UNISON at them before removing them."
else
  if [ "$KEEP" = true ]; then
    echo "Dead (moved into the state vault after confirmation, --keep):"
  else
    echo "Dead (deleted after confirmation):"
  fi
  if [ ${#DEAD_PATH[@]} -eq 0 ]; then
    echo "  none"
  else
    for i in "${!DEAD_PATH[@]}"; do
      echo "  ${DEAD_KIND[i]}  ${DEAD_PATH[i]}"
      echo "        ${DEAD_WHY[i]}"
    done
  fi
  echo
  echo "Live (never deleted):"
  if [ ${#LIVE[@]} -eq 0 ]; then echo "  none"; else
    for l in "${LIVE[@]}"; do echo "  $l"; done
  fi
  echo
  echo "State vault: $VSTAT"
  if [ ${#TO_VAULT[@]} -gt 0 ]; then
    echo "  ${#TO_VAULT[@]} plain-side archive(s) move from $SRC_REAL into $VAULT_STATE"
    echo "  after confirmation ('vera migrate-state --vault-only'; each fp* moves with its ar*)."
    echo "  vera sync places those sides in the vault from then on; a peer that initiates"
    echo "  a plain pair with this node must run vera v2.4.0 or later before its next sync."
  elif [ -n "$VAULT_WHY" ]; then
    echo "  plain-side archives stay in plaintext: $VAULT_WHY"
  else
    echo "  no plain-side archives to move"
  fi
  echo
  echo "Not synced in $STALE_DAYS+ days (kept; vera cannot tell whether the peer is gone --"
  echo "a prompt to look, not evidence. If the peer is really gone: --retire <hash>):"
  if [ ${#RETIRED[@]} -eq 0 ]; then echo "  none"; else
    for l in "${RETIRED[@]}"; do echo "  $l"; done
  fi
  echo
  echo "Stray unison state (report-only; delete with --retire-dir <path>):"
  if [ ${#STRAY_PATH[@]} -eq 0 ]; then echo "  none"; else
    for i in "${!STRAY_PATH[@]}"; do print_stray "${STRAY_KIND[i]}" "${STRAY_PATH[i]}"; done
  fi
  echo
  echo "Report only (outside vera's hands):"
  for l in ${REPORT+"${REPORT[@]}"}; do echo "  $l"; done
  echo "  APFS local snapshots keep deleted files for about 24 hours:"
  echo "      tmutil listlocalsnapshots /"
  echo "      sudo tmutil deletelocalsnapshots <date>   # machine-wide; gives up the local undo window"
  echo "  Time Machine may hold copies of unison state and sync records:"
  tm_paths=(${IN_USE+"${IN_USE[@]}"})
  [ -n "$DORMANT" ] && tm_paths+=("$DORMANT")
  for p in "${tm_paths[@]}"; do
    echo "      tmutil isexcluded $(shell_quote "$p")   # exclude: tmutil addexclusion $(shell_quote "$p")"
  done
  fav="$HOME/Library/Application Support/VeraCrypt/Favorite Volumes.xml"
  if [ -f "$fav" ]; then
    echo "  VeraCrypt favourites name container paths: $fav"
    echo "      review in VeraCrypt: Favorites > Organize Favorite Volumes"
  fi
fi
echo

#############################################################################
# Act
#############################################################################
# --retire acts on the named archives only; a plain run on dead residue and
# the plain-side archives headed for the vault.
N_VAULT=0
if [ ${#RETIRE[@]} -gt 0 ]; then
  TARGETS=("${RETIRE_FILES[@]}")
elif [ ${#RETIRE_DIRS[@]} -gt 0 ]; then
  TARGETS=("${RDIR_PATH[@]}")
else
  TARGETS=(${DEAD_PATH+"${DEAD_PATH[@]}"})
  N_VAULT=${#TO_VAULT[@]}
fi
TARGET_COUNT=${#TARGETS[@]}
if [ "$KEEP" = true ]; then VERB="moved into the state vault"; else VERB="deleted"; fi

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: $TARGET_COUNT item(s) would be $VERB, $N_VAULT archive(s) would move into the state vault. Nothing was changed."
  exit 0
fi
if [ "$TARGET_COUNT" -eq 0 ] && [ "$N_VAULT" -eq 0 ]; then
  echo "Nothing to delete."
  exit 0
fi
if [ "$RUNNING" = true ]; then
  error_msg "A unison process is running; nothing deleted or moved. Re-run when it finishes."
  exit 1
fi
if [ "$ASSUME_YES" != true ]; then
  ans=""
  q="${TARGET_COUNT} item(s) ${VERB}"
  [ "$N_VAULT" -gt 0 ] && q="$q, $N_VAULT archive(s) moved into the state vault"
  read -r -p "Proceed: $q? [y/N] " ans || ans=""
  case "$ans" in
    [yY]|[yY][eE][sS]) ;;
    *) echo "Declined. Nothing deleted or moved."; exit 0 ;;
  esac
fi

FAILED=0

# --keep: copy into <vault>/kept/<timestamp>/<original absolute path>,
# verify, then remove the original. Never overwrites: a fresh directory per
# run, refused if it already exists.
KEEP_DEST=""
if [ "$KEEP" = true ] && [ "$TARGET_COUNT" -gt 0 ]; then
  keep_root=$(cd -P "$HOME/$VAULT_NAME/.." 2>/dev/null && pwd -P) || {
    error_msg "Cannot resolve the state vault ('$HOME/$VAULT_NAME/..'); nothing moved."
    exit 1
  }
  KEEP_DEST="$keep_root/kept/$(date '+%Y%m%d-%H%M%S')"
  if [ -e "$KEEP_DEST" ]; then
    error_msg "'$KEEP_DEST' already exists; nothing moved. Re-run in a second."
    exit 1
  fi
fi

# Remove (or keep) one item. Args: kind path
remove_item() {
  local kind="$1" p="$2" dest
  if [ "$KEEP" != true ]; then
    if [ "$kind" = dir ]; then rm -rf -- "$p"; else rm -f -- "$p"; fi
    return
  fi
  dest="$KEEP_DEST$p"
  mkdir -p "$(dirname "$dest")" || return 1
  cp -Rp "$p" "$dest" || return 1
  if [ "$kind" = dir ]; then
    diff -rq "$p" "$dest" >/dev/null || { error_msg "kept copy of '$p' differs; original left in place"; return 1; }
    rm -rf -- "$p"
  else
    cmp -s "$p" "$dest" || { error_msg "kept copy of '$p' differs; original left in place"; return 1; }
    rm -f -- "$p"
  fi
}

done_n=0
if [ ${#RETIRE[@]} -gt 0 ]; then
  for f in "${RETIRE_FILES[@]}"; do
    if remove_item file "$f"; then done_n=$((done_n + 1)); else FAILED=1; fi
  done
elif [ ${#RETIRE_DIRS[@]} -gt 0 ]; then
  # Re-check at deletion time: still absolute, still under $HOME, and not a
  # unison dir in use (or inside one) now.
  for i in "${!RDIR_PATH[@]}"; do
    p="${RDIR_PATH[i]}"; ok=true
    case "$p" in "$HOME_REAL"/?*) ;; *) ok=false ;; esac
    while IFS= read -r u; do
      case "$p" in "$u"|"$u"/*) ok=false ;; esac
    done < <(unison_dirs_in_use)
    if [ "$ok" != true ]; then
      warn_msg "'$p' is no longer stray; left in place."
      FAILED=1; continue
    fi
    [ -e "$p" ] || continue
    kind=file; [ "${RDIR_KIND[i]}" = dir ] && kind=dir
    if remove_item "$kind" "$p"; then done_n=$((done_n + 1)); else FAILED=1; fi
  done
else
  for i in ${DEAD_PATH+"${!DEAD_PATH[@]}"}; do
    p="${DEAD_PATH[i]}"
    if [ "${DEAD_KIND[i]}" = dir ]; then
      # Re-check at deletion time: still the dormant directory (or the
      # legacy record directory), still absolute, and ~/.unison
      # still exists.
      if { [ "$p" != "$(dormant_unison_dir)" ] && [ "$p" != "$LEGACY_RECORDS" ]; } \
         || [ "${p#/}" = "$p" ]; then
        warn_msg "'$p' is no longer dormant; left in place."
        FAILED=1; continue
      fi
      if remove_item dir "$p"; then done_n=$((done_n + 1)); else FAILED=1; fi
    else
      [ -e "$p" ] || continue
      if remove_item file "$p"; then done_n=$((done_n + 1)); else FAILED=1; fi
    fi
  done
fi

if [ "$TARGET_COUNT" -gt 0 ]; then
  if [ "$KEEP" = true ]; then
    echo "Moved $done_n item(s) into $KEEP_DEST."
  else
    echo "Deleted $done_n item(s)."
  fi
fi

# Live plain-side archives: migrate-state's vault pass does the move (dead
# residue, including stale locks, is gone first, so no stale lk* blocks it).
# Dev tree: bin/migrate_state.sh beside this script. Installed:
# libexec/migrate-state beside libexec/clean.
if [ "$N_VAULT" -gt 0 ]; then
  self_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  migrate=""
  for cand in "$self_dir/migrate_state.sh" "$self_dir/migrate-state"; do
    [ -x "$cand" ] && { migrate="$cand"; break; }
  done
  if [ -z "$migrate" ]; then
    error_msg "Cannot find vera migrate-state beside '$self_dir'; plain-side archives left in place."
    FAILED=1
  else
    echo
    echo "Moving plain-side archives into the state vault (vera migrate-state --vault-only):"
    VERA_PROG="vera migrate-state" "$migrate" --vault-only --yes 2>&1 | sed 's/^/  | /'
    [ "${PIPESTATUS[0]}" -eq 0 ] || FAILED=1
    moved=0
    for f in "${TO_VAULT[@]}"; do
      b=$(basename "$f")
      if [ ! -e "$f" ] && [ -f "$VAULT_STATE/$b" ]; then
        moved=$((moved + 1))
      else
        warn_msg "$b did not move into the state vault; left in '$(dirname "$f")'."
        FAILED=1
      fi
    done
    echo "Moved $moved of $N_VAULT archive(s) into the state vault."
  fi
fi

if [ "$done_n" -gt 0 ] || [ "$N_VAULT" -gt 0 ]; then
  echo "Removed files are unlinked, not overwritten: local APFS snapshots keep them for"
  echo "about 24 hours (see the commands above)."
fi
exit "$FAILED"
