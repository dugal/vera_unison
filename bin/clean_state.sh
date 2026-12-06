#!/usr/bin/env bash
#
# clean_state.sh
#
# Purpose:
#   `vera clean` (reclassified for v3.1.0). Removes vera's
#   own plaintext unison residue on this node. Plaintext unison state is
#   removed, never moved: since v3.0.0 `vera sync` refuses every side whose
#   state is not in encrypted storage, with one exception -- a plain side on
#   a node with no state vault, which `vera sync --allow-unvaulted-peer` on
#   the other node may still use.
#
# Classes (design 2026-11-30; v3.1.0 classification, 2026-12-05):
#   dead           -- deleted after one confirmation:
#                     the dormant unison directory (the macOS Library
#                     fallback while ~/.unison exists), unison.log* in
#                     $HOME and in the unison directories in use, the
#                     pre-v3.0.0 sync records in ~/.vera-sync,
#                     fp*/sc* with no matching ar*, stale lk*, and every
#                     ar* (with its fp*/sc*) in a plaintext unison dir whose
#                     pair has
#                       - a container root (inside a mounted container, or
#                         container-shaped: <base>/mount/<name>/<name>) --
#                         on any node; v3 keeps a container's state inside
#                         the container and refuses to sync while this exists;
#                       - a plain-directory root vera syncs ($HOME/<name>,
#                         or a $HOME/<name> link's target, or
#                         /Volumes/<ssd>/<name>) on a node WITH a state
#                         vault (mounted or not -- as `vera sync` decides),
#                         where a plain side's state belongs in the vault;
#                       - a local root that is provably gone.
#   kept           -- an ar* whose plain-directory root vera syncs, on a node
#                     with NO state vault: it may serve `vera sync
#                     --allow-unvaulted-peer` from the other node. Listed by
#                     root name; deleted only by `--retire <name>`.
#   stray          -- unison state nothing vera reads, report-only:
#                     `.unison` dirs under $HOME other than the dirs in use
#                     and the dormant dir, unison.log* below $HOME's top
#                     level outside them (stray_unison_state), and
#                     ar* whose roots vera does not manage. A deliberate
#                     non-vera unison setup looks the same; deleted only by
#                     `--retire <path>` (a stray archive by its ar* file
#                     path, which takes its fp*/sc* with it).
#   report-only    -- outside vera's hands (local snapshots, Time Machine,
#                     VeraCrypt favourites) and archives whose header is not
#                     recognized; printed with the commands to act on them.
#
# --retire <item> (v3.1.0; hash form dropped 2026-12-06): <item>
# is exactly what this run's listing prints -- a kept root's name, or a
# stray path (a .unison dir, a unison.log*, or a stray archive's ar* file;
# any spelling that resolves to it) -- and must match exactly one retirable
# item, else exit 1 with nothing changed. A bare archive hash is not an
# item. Deleting a pair's archive is a plain delete that records
# nothing; the pair's next sync starts fresh.
#
# Safety rules:
#   - Unison directories are resolved through find_unison_dir's cascade
#     (lib/common.sh), never hard-coded here. A unison dir in use that lies
#     inside a mounted container (e.g. $UNISON pointing into the vault) is
#     encrypted state, not plaintext, and is never scanned.
#   - Archive roots are read from the plaintext header (archive_header_roots),
#     never `unison -showarchive` (it runs a real sync).
#   - Nothing is deleted while a unison process is running.
#   - --dry-run changes nothing; without --yes, one confirmation covers the
#     whole listed set and anything but y/yes changes nothing.
#   - --keep moves dead (or retired) residue into <vault>/kept/<timestamp>/
#     <original path> instead of deleting it: copied, verified, then the
#     original removed. Outside the vault's state dir and internal dir, so
#     unison never reads it and vera never syncs it. Requires the vault
#     mounted.
#

usage() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [--dry-run] [--yes] [--keep] [--retire <item>...] [-h|--help]
  Remove vera's own plaintext unison residue on this node. Lists every item,
  classified, then deletes dead residue after one confirmation. Plaintext
  unison state is removed, never moved; a pair whose archive is removed
  starts fresh on its next sync.

  --dry-run        List the classification and exit; change nothing.
  --yes            Do not prompt (unattended).
  --keep           Move dead (or --retire'd) residue into the state vault
                   (<vault>/kept/<timestamp>/) instead of deleting it.
                   Needs the vault mounted ('vera create --vault', 'vera mount').
  --retire <item>  Delete exactly one listed item and nothing else (and not
                   the dead residue): <item> is what this run's listing
                   prints -- a kept root's name (every plaintext archive of
                   that root), or a stray path: a .unison dir, a unison.log*,
                   or a stray archive file (ar<hash>, which takes its fp/sc
                   with it). It must match exactly one retirable item in
                   this run, or nothing changes. Repeatable. The pair's
                   next sync starts fresh: only retire a pair whose peer is
                   really gone or that you mean to start over.
  -h, --help       Show this help and exit.

  Classes:
    dead              deleted: the dormant unison directory, unison.log*,
                      the old ~/.vera-sync sync records, orphan fp*/sc*,
                      stale lk*, and plaintext archives v3 never uses --
                      a container root's (any node), a plain directory's on
                      a node with a state vault (mounted or not), and any
                      whose local root is provably gone
    kept              a plain directory's archive on a node with no state
                      vault: it may serve 'vera sync --allow-unvaulted-peer'
                      from the other node -- delete with --retire <name>
    stray             report-only: .unison dirs under \$HOME other than the
                      ones in use, unison.log* below \$HOME's top level, and
                      archives whose roots vera does not manage; a non-vera
                      unison setup looks the same -- delete one with
                      --retire <path> (an archive by its ar* file path)
    report-only       outside vera's hands; printed with commands

  Gaining a vault: on a node that later runs 'vera create --vault', its kept
  archives turn dead (a plain side's state now belongs in the vault), and
  'vera clean' deletes them; those pairs start fresh on their next sync.

Examples:
  ${VERA_PROG:-$0} --dry-run             # show what would be deleted; change nothing
  ${VERA_PROG:-$0}                       # delete dead residue after one confirmation
  ${VERA_PROG:-$0} --retire notes        # delete a kept root's plaintext archives
  ${VERA_PROG:-$0} --retire ~/home/.unison   # delete one listed stray dir
  ${VERA_PROG:-$0} --retire ~/.unison/ar0123abcd   # delete one listed stray archive (with its fp/sc)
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

VERSION="v3.1.0"

# An archive not written for this many days is marked as not synced lately.
STALE_DAYS=90

DRY_RUN=false
ASSUME_YES=false
KEEP=false
RETIRE=()

while [ $# -gt 0 ]; do
  case "$1" in
    --version) echo "$VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --yes)     ASSUME_YES=true; shift ;;
    --keep)    KEEP=true; shift ;;
    --retire)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        error_msg "--retire needs an item: a kept root's name or a stray path (a .unison dir, a unison.log*, or a stray archive file), as 'vera clean --dry-run' lists them."
        usage >&2; exit 1
      fi
      RETIRE+=("$2"); shift 2 ;;
    --retire-dir|--retire-dir=*)
      error_msg "--retire-dir was removed in v3.1.0: use '--retire <path>' with the stray path as listed."
      exit 1 ;;
    *) error_msg "Unknown argument '$1'."; usage >&2; exit 1 ;;
  esac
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

# The local veracrypt mount points (last field of each listing line).
VC_MPS=()
while IFS= read -r _line; do
  # shellcheck disable=SC2086
  set -- $_line
  [ $# -ge 4 ] && VC_MPS+=("${!#}")
done < <(veracrypt --text --list 2>/dev/null)
set --

# True when <path> (existing) resolves inside a mounted veracrypt container.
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
  local root="$1" v top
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
  local root="$1" e t r rest
  case "$root" in
    "$HOME_REAL"/*/*|"$HOME"/*/*) ;;
    "$HOME_REAL"/?*) printf '%s\n' "${root#"$HOME_REAL"/}"; return 0 ;;
    "$HOME"/?*)      printf '%s\n' "${root#"$HOME"/}"; return 0 ;;
  esac
  case "$root" in
    /Volumes/*/*)
      rest="${root#/Volumes/}"; rest="${rest#*/}"
      case "$rest" in */*|"") ;; *) printf '%s\n' "$rest"; return 0 ;; esac ;;
  esac
  for e in "$HOME"/* "$HOME"/.[!.]*; do
    [ -L "$e" ] || continue
    t=$(readlink "$e") || continue
    case "$t" in /*) ;; *) t="$HOME_REAL/$t" ;; esac
    if [ "$t" = "$root" ]; then basename "$e"; return 0; fi
    case "$t" in */Library/CloudStorage/*) continue ;; esac
    r=$(cd -P "$e" 2>/dev/null && pwd -P) || continue
    if [ "$r" = "$root" ]; then basename "$e"; return 0; fi
  done
  return 1
}

# The state vault. Classification keys on whether this node HAS one
# -- mounted or not, as `vera sync` decides -- never on whether it is
# mounted now.
VSTAT=$(local_vault_status "$HOME" ${VC_MPS+"${VC_MPS[@]}"})
HAS_VAULT=true
[ "$VSTAT" = absent ] && HAS_VAULT=false

if [ "$KEEP" = true ] && [ "$VSTAT" != mounted ]; then
  error_msg "--keep moves dead residue into the state vault, and it is not mounted here ($VSTAT). Create it with 'vera create --vault' and mount it with 'vera mount', or run without --keep to delete dead residue."
  exit 1
fi

#############################################################################
# Inventory
#############################################################################
DORMANT=$(dormant_unison_dir)
IN_USE=(); PLAIN_DIRS=(); ENC_DIRS=()
while IFS= read -r d; do
  [ -n "$d" ] || continue
  IN_USE+=("$d")
  if inside_mount "$d"; then ENC_DIRS+=("$d"); else PLAIN_DIRS+=("$d"); fi
done < <(unison_dirs_in_use)

RUNNING=false
unison_running && RUNNING=true

# Dead: parallel arrays of path and reason; DEAD_KIND is dir|file.
DEAD_PATH=(); DEAD_WHY=(); DEAD_KIND=()
REPORT=()
# Kept (plain root, no vault): one entry per ar* file, with its root name,
# hash and display line.
KEPT_NAME=(); KEPT_HASH=(); KEPT_DIR=(); KEPT_LINE=()
# Stray archives (roots vera does not manage): one entry per ar* file, each
# its own retirable item by its (resolved) file path.
SAR_FILE=(); SAR_HASH=(); SAR_DIR=(); SAR_LINE=()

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

# Add an archive set (ar*, then its fp*/sc*) to the dead set.
add_dead_archive() {  # <dir> <hash> <reason>
  local p
  add_dead file "$1/ar$2" "$3"
  for p in fp sc; do
    [ -f "$1/$p$2" ] && add_dead file "$1/$p$2" "travels with ar$2"
  done
}

for dir in ${PLAIN_DIRS+"${PLAIN_DIRS[@]}"}; do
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
    stale=""
    [ "$age" -ge "$STALE_DAYS" ] && stale="; not synced in $STALE_DAYS+ days"
    pair="root $rp <-> $peer  last written $when$stale"
    # This node's roots of the pair: its own, plus the other when it is on
    # the same host (an SSD pair keeps both archives here).
    roots=("$rp")
    if [ "$h1" = "$rh" ] && [ "$p1" = "$rp" ]; then
      [ "$h2" = "$rh" ] && roots+=("$p2")
    else
      [ "$h1" = "$rh" ] && roots+=("$p1")
    fi
    container=""
    for r in "${roots[@]}"; do
      root_is_container "$r" && { container="$r"; break; }
    done
    if [ -n "$container" ]; then
      add_dead_archive "$dir" "$hash" "container root $container: v3 keeps a container's unison state inside the container and never reads this ($pair)"
      continue
    fi
    if [ ! -e "$rp" ] && ! root_may_return "$rp" >/dev/null; then
      add_dead_archive "$dir" "$hash" "local root $rp no longer exists (pair: $peer)"
      continue
    fi
    # The name vera syncs this pair under: from this node's first managed
    # root (an SSD pair's SSD-side archive names its $HOME side too).
    name=""
    for r in "${roots[@]}"; do
      name=$(managed_root_name "$r") && break
      name=""
    done
    if [ -n "$name" ]; then
      if [ "$HAS_VAULT" = true ]; then
        add_dead_archive "$dir" "$hash" "plain directory '$name' on a node with a state vault ($VSTAT): its state belongs in the vault and v3 never reads this ($pair)"
      else
        KEPT_NAME+=("$name"); KEPT_HASH+=("$hash"); KEPT_DIR+=("$dir")
        KEPT_LINE+=("$f  $pair")
      fi
      continue
    fi
    SAR_FILE+=("$f"); SAR_HASH+=("$hash"); SAR_DIR+=("$dir"); SAR_LINE+=("$pair")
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

# Unique kept names, in listing order: each is one retirable item, covering
# every plaintext dir that holds an archive of that root.
uniq_lines() { awk '!seen[$0]++'; }
KNAMES=()
while IFS= read -r l; do [ -n "$l" ] && KNAMES+=("$l"); done \
  < <(for x in ${KEPT_NAME+"${KEPT_NAME[@]}"}; do printf '%s\n' "$x"; done | uniq_lines)

# Stray unison state: report-only, never dead. Parallel arrays of
# kind (dir|log) and resolved path.
STRAY_KIND=(); STRAY_PATH=()
while IFS= read -r _line; do
  [ -n "$_line" ] || continue
  STRAY_KIND+=("${_line%% *}"); STRAY_PATH+=("${_line#* }")
done < <(stray_unison_state)

# A --retire hint argument: as listed when it needs no quoting, else
# shell-quoted.
hint_arg() {
  case "$1" in
    *[!A-Za-z0-9._/@%+=:,-]*|"") shell_quote "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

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
# --retire: each item must match exactly one retirable item listed in this
# run -- a kept root's name, or a stray path (dir, log, or archive file).
# Resolved before anything else happens; any failure changes nothing.
#############################################################################
# Targets: parallel arrays of kind (dir|file), path, and whether a path is a
# stray path (re-checked at deletion time).
RT_KIND=(); RT_PATH=(); RT_STRAY=()
# Display: one line per retired item.
RT_SHOW=()
RT_ARCHIVES=false
RT_STRAYS=false
add_rt() {  # <kind> <path> <stray:true|false>
  local q
  for q in ${RT_PATH+"${RT_PATH[@]}"}; do [ "$q" = "$2" ] && return 0; done
  RT_KIND+=("$1"); RT_PATH+=("$2"); RT_STRAY+=("$3")
}
# Add an archive set's files to the targets; fails when it is locked.
add_rt_archive() {  # <dir> <hash>
  local p
  if [ -e "$1/lk$2" ]; then
    error_msg "ar$2 in '$1' is locked ('$1/lk$2'); refusing to retire it. Run 'vera clean' first to remove a stale lock."
    return 1
  fi
  for p in ar fp sc; do
    [ -f "$1/$p$2" ] && add_rt file "$1/$p$2" false
  done
  return 0
}

if [ ${#RETIRE[@]} -gt 0 ]; then
  bad=false
  for item in "${RETIRE[@]}"; do
    matches=0; m_kind=""; m_idx=""
    for i in ${KNAMES+"${!KNAMES[@]}"}; do
      [ "${KNAMES[i]}" = "$item" ] && { matches=$((matches + 1)); m_kind=name; m_idx=$i; }
    done
    if r=$(resolve_named_path "$item"); then
      for i in ${STRAY_PATH+"${!STRAY_PATH[@]}"}; do
        [ "${STRAY_PATH[i]}" = "$r" ] && { matches=$((matches + 1)); m_kind=path; m_idx=$i; }
      done
      for i in ${SAR_FILE+"${!SAR_FILE[@]}"}; do
        [ "${SAR_FILE[i]}" = "$r" ] && { matches=$((matches + 1)); m_kind=archive; m_idx=$i; }
      done
    fi
    if [ "$matches" -eq 0 ]; then
      error_msg "--retire '$item' is not listed as retirable in this run (a kept root's name, or a stray path: a .unison dir, a unison.log*, or a stray archive file); refusing. Run 'vera clean --dry-run' for the list."
      bad=true; continue
    fi
    if [ "$matches" -gt 1 ]; then
      error_msg "--retire '$item' matches more than one listed item; refusing."
      bad=true; continue
    fi
    case "$m_kind" in
      name)
        n="${KNAMES[m_idx]}"
        RT_SHOW+=("kept root '$n' -- every plaintext archive of it:")
        for i in "${!KEPT_NAME[@]}"; do
          [ "${KEPT_NAME[i]}" = "$n" ] || continue
          RT_SHOW+=("    ${KEPT_LINE[i]}")
          add_rt_archive "${KEPT_DIR[i]}" "${KEPT_HASH[i]}" || bad=true
        done
        RT_ARCHIVES=true ;;
      archive)
        RT_SHOW+=("stray archive ${SAR_FILE[m_idx]} (with its fp/sc):")
        RT_SHOW+=("    ${SAR_LINE[m_idx]}")
        add_rt_archive "${SAR_DIR[m_idx]}" "${SAR_HASH[m_idx]}" || bad=true
        RT_ARCHIVES=true ;;
      path)
        k=file; [ "${STRAY_KIND[m_idx]}" = dir ] && k=dir
        RT_SHOW+=("stray unison ${STRAY_KIND[m_idx]} ${STRAY_PATH[m_idx]}")
        add_rt "$k" "${STRAY_PATH[m_idx]}" true
        RT_STRAYS=true ;;
    esac
  done
  [ "$bad" = true ] && exit 1
fi

#############################################################################
# Report
#############################################################################
echo "Unison directories in use: ${PLAIN_DIRS[*]:-none}"
for d in ${ENC_DIRS+"${ENC_DIRS[@]}"}; do
  echo "  (also in use, inside a mounted container -- encrypted, not scanned: $d)"
done
[ -n "$DORMANT" ] && echo "Dormant unison directory:  $DORMANT"
echo "State vault: $VSTAT"
echo

if [ ${#RETIRE[@]} -gt 0 ]; then
  if [ "$KEEP" = true ]; then
    echo "Retire (moved into the state vault, --keep):"
  else
    echo "Retire (delete):"
  fi
  for l in "${RT_SHOW[@]}"; do echo "  $l"; done
  echo "  files:"
  for p in "${RT_PATH[@]}"; do echo "    $p"; done
  echo
  if [ "$RT_ARCHIVES" = true ]; then
    echo "WARNING: the pair's next sync starts fresh. An archive's name is derived"
    echo "from the two roots of its pair; without it unison treats the next sync"
    echo "as a first sync: files deleted on one side since the last sync come"
    echo "back, or the sync fails with \"inconsistent state\" if the peer still holds"
    echo "its half. Only retire a pair whose peer is really gone or that you mean"
    echo "to start over."
  fi
  if [ "$RT_STRAYS" = true ]; then
    echo "vera never reads stray unison state, but a unison setup outside vera"
    echo "could: make sure nothing points UNISON at it before removing it."
  fi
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
  echo "Kept (plain directories, no state vault here; may serve 'vera sync --allow-unvaulted-peer'):"
  if [ ${#KNAMES[@]} -eq 0 ]; then echo "  none"; else
    for n in "${KNAMES[@]}"; do
      echo "  $n"
      for i in "${!KEPT_NAME[@]}"; do
        [ "${KEPT_NAME[i]}" = "$n" ] && echo "        ${KEPT_LINE[i]}"
      done
      echo "        delete: vera clean --retire $(hint_arg "$n")   # the pair's next sync starts fresh"
    done
  fi
  echo
  echo "Stray unison state (report-only; nothing vera reads, but a non-vera setup looks the same):"
  if [ ${#STRAY_PATH[@]} -eq 0 ] && [ ${#SAR_FILE[@]} -eq 0 ]; then echo "  none"; else
    for i in ${STRAY_PATH+"${!STRAY_PATH[@]}"}; do
      print_stray "${STRAY_KIND[i]}" "${STRAY_PATH[i]}"
      echo "        delete: vera clean --retire $(shell_quote "${STRAY_PATH[i]}")"
    done
    for i in ${SAR_FILE+"${!SAR_FILE[@]}"}; do
      echo "  archive  ${SAR_FILE[i]}  (roots vera does not manage)"
      echo "        ${SAR_LINE[i]}"
      echo "        delete: vera clean --retire $(shell_quote "${SAR_FILE[i]}")   # with its fp/sc"
    done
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
  for p in ${tm_paths+"${tm_paths[@]}"}; do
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
# --retire acts on the named items only; a plain run on dead residue only.
if [ ${#RETIRE[@]} -gt 0 ]; then
  TARGET_COUNT=${#RT_PATH[@]}
else
  TARGET_COUNT=${#DEAD_PATH[@]}
fi
if [ "$KEEP" = true ]; then VERB="moved into the state vault"; else VERB="deleted"; fi

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: $TARGET_COUNT item(s) would be $VERB. Nothing was changed."
  exit 0
fi
if [ "$TARGET_COUNT" -eq 0 ]; then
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
  [ "$RT_ARCHIVES" = true ] && q="$q; the pair's next sync starts fresh"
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
if [ "$KEEP" = true ]; then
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
  for i in "${!RT_PATH[@]}"; do
    p="${RT_PATH[i]}"
    if [ "${RT_STRAY[i]}" = true ]; then
      # Re-check at deletion time: still absolute, still under $HOME, and
      # not a unison dir in use (or inside one) now.
      ok=true
      case "$p" in "$HOME_REAL"/?*) ;; *) ok=false ;; esac
      while IFS= read -r u; do
        case "$p" in "$u"|"$u"/*) ok=false ;; esac
      done < <(unison_dirs_in_use)
      if [ "$ok" != true ]; then
        warn_msg "'$p' is no longer stray; left in place."
        FAILED=1; continue
      fi
    fi
    [ -e "$p" ] || continue
    if remove_item "${RT_KIND[i]}" "$p"; then done_n=$((done_n + 1)); else FAILED=1; fi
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

if [ "$KEEP" = true ]; then
  echo "Moved $done_n item(s) into $KEEP_DEST."
else
  echo "Deleted $done_n item(s)."
fi

if [ "$done_n" -gt 0 ]; then
  echo "Removed files are unlinked, not overwritten: local APFS snapshots keep them for"
  echo "about 24 hours (see the commands above)."
fi
exit "$FAILED"
