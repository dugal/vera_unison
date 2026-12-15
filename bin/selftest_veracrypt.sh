#!/usr/bin/env bash
#
# selftest_veracrypt.sh  (invoked as: vera selftest)
#
# Post-install end-to-end functional smoke for vera_unison. Two tiers:
#
#   Default (`vera selftest`) -- the SYNC smoke. Proves that an install actually
#   WORKS -- not just that the entrypoints start -- by driving the real vera sync
#   through a LIVE unison run and asserting that the seeded vera-sync.prf ignore
#   patterns (.DS_Store, ._*, .worktrees, ...) are honoured by unison,
#   while real content transfers. veracrypt is MOCKED (zero containers), no sudo,
#   fully unattended -- this is the `.publish.yaml` verify.smoke that stays green
#   in a clean `brew install` container.
#
#   `--full` -- the WHOLE-PIPELINE smoke. Drives a REAL
#   create -> mount -> sync -> unmount cycle over a throwaway ~10MB VeraCrypt
#   container in an isolated temp HOME (password via `vera create/mount --stdin`),
#   then remounts it and retires it with `vera delete` (typed confirmation on
#   stdin), asserting the container file, mount dir and link are gone. A
#   last stage turns a small synthetic tree into a second container with
#   `vera create --from`, checks the copy's attributes with native tools, and
#   deletes it too. The EXIT trap's hand cleanup is only a fallback for a run
#   that fails first; `--keep` skips both delete stages.
#   Requires veracrypt + macFUSE + non-interactive sudo; when any is absent it
#   SKIPs cleanly (exit 0) so the clean-container release gate and CI stay green.
#
# Modeled on issue-mgmt's `issue admin selftest` and release-mgmt-selftest.
#
# Isolation guarantee (the load-bearing safety property): the ONLY sync source
# is synthetic throwaway data, never the operator's real dataset.
#   - Runs entirely inside a `mktemp -d` scratch, removed on exit (--keep
#     retains it).
#   - HOME is pinned to a temp dir, and `dscl` is mocked so vera sync's
#     canonical_home_local() resolves to that temp HOME -- the real user record
#     (and thus the real home) is never consulted.
#   - `veracrypt --text --list` is mocked to list only a synthetic state vault
#     (`vera-state`, a plain directory standing in for a mounted vault, which
#     vera sync never syncs), so no real mounted container can become a sync
#     source. Since v3.0.0 a plain `-d` side needs a mounted vault to hold its
#     unison state, so the smoke also proves the state lands there and not in
#     the plaintext unison directory.
#   - The only thing synced is a synthetic `-d smoketest` directory created
#     under the temp HOME.
#   - The destination is a THROWAWAY hdiutil disk image mounted under a unique
#     volume name, detached and deleted on exit. The operator's real SSDs,
#     ~/.unison, and home directory are never read or written.
#   - No network (SSD mode makes no SSH calls); no sudo (hdiutil attach/detach
#     and the -d mkdir need none).
#
# Idempotent: each run starts from a fresh scratch dir and a uniquely-named
# volume, so re-runs and crashed prior runs do not collide.
#
# Requires `unison` and `hdiutil` (macOS) on PATH; fails by name if absent.
#
# Exit status: 0 all checks passed; 1 a named check failed; 2 usage error.

set -u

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

# Source libraries here
source_library "common.sh" || exit 1

VERSION="v3.4.0"

usage() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [--full] [--keep] [-h|--help] [--version]

Post-install end-to-end smoke for vera_unison, in two tiers:

Default (sync smoke): drives the real vera sync against a throwaway disk image
with a synthetic dataset, fully isolated from the operator's real home, SSDs,
and ~/.unison. Verifies that the seeded vera-sync.prf ignore patterns are
honoured by a live unison run. veracrypt is mocked; no sudo; unattended.

--full (whole-pipeline smoke): drives a REAL vera create -> mount -> sync ->
unmount cycle over a throwaway ~10MB VeraCrypt container in an isolated temp
HOME, then remounts it and retires it with vera delete; finally turns a small
synthetic tree into a second container with vera create --from, checks the
copied attributes, and deletes it. Requires veracrypt + macFUSE + non-interactive sudo (run 'sudo -v' first
to cache credentials); SKIPs cleanly (exit 0) when any is unavailable.

Options:
  --full       Run the real create/mount/sync/unmount/delete pipeline and the
               create --from stage instead of the mocked sync smoke. SKIPs
               (exit 0) when veracrypt/macFUSE/sudo are unavailable.
  --keep       Retain the scratch dir and leave the volume attached (for
               inspection); with --full, also skip both vera delete stages.
               Default removes both on exit.
  -h --help    Print this message and exit 0.
  --version    Print the version and exit 0.

Exit status: 0 pass (or --full skipped); 1 a named check failed; 2 usage error.
EOF
}

KEEP=false
FULL=false
while [ $# -gt 0 ]; do
  case "$1" in
    --full) FULL=true; shift ;;
    --keep) KEEP=true; shift ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "$VERSION"; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done

# --- Resolve the vera sync under test ---------------------------------------
# Prefer an explicit override, then the installed libexec sibling (brew
# layout: libexec/selftest beside libexec/sync), then the source-tree script
# (dev). No PATH fallback: the vera-* shims were removed in v3.0.0,
# and a PATH lookup could pick up a different install than the one under test.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# --full whole-pipeline smoke. Real create -> mount -> sync -> unmount
# over a throwaway ~10MB VeraCrypt container in an isolated temp HOME. SKIPs
# (exit 0) when veracrypt/macFUSE/non-interactive-sudo are unavailable so the
# clean-container release gate and CI stay green.
# ============================================================================

# Resolve the `vera` dispatcher: explicit override, dev-tree sibling, installed
# libexec->bin sibling, then PATH.
resolve_vera() {
  if [ -n "${VERA_BIN:-}" ]; then printf '%s\n' "$VERA_BIN"; return; fi
  if [ -x "$SELF_DIR/vera" ]; then printf '%s\n' "$SELF_DIR/vera"; return; fi
  if [ -x "$SELF_DIR/../bin/vera" ]; then printf '%s\n' "$SELF_DIR/../bin/vera"; return; fi
  command -v vera 2>/dev/null && return
  return 1
}

run_full_pipeline() {
  # --- SKIP preconditions (exit 0 so gates stay green) ---------------------
  local skip_reason=""
  command -v veracrypt >/dev/null 2>&1 || skip_reason="veracrypt not on PATH"
  if [ -z "$skip_reason" ] && [ ! -e /Library/Filesystems/macfuse.fs ]; then
    skip_reason="macFUSE not installed (/Library/Filesystems/macfuse.fs absent)"
  fi
  if [ -z "$skip_reason" ] && ! command -v unison >/dev/null 2>&1; then
    skip_reason="unison not on PATH"
  fi
  if [ -z "$skip_reason" ] && ! command -v hdiutil >/dev/null 2>&1; then
    skip_reason="hdiutil not on PATH (macOS-only)"
  fi
  if [ -z "$skip_reason" ] && ! sudo -n true 2>/dev/null; then
    skip_reason="sudo cannot run non-interactively (run 'sudo -v' first to cache credentials)"
  fi
  if [ -n "$skip_reason" ]; then
    echo "SKIP: vera selftest --full ($skip_reason)."
    echo "      The real create/mount/sync/unmount cycle needs veracrypt + macFUSE"
    echo "      + non-interactive sudo. Default 'vera selftest' still covers the"
    echo "      live-unison sync smoke without them."
    return 0
  fi

  local VERA
  VERA="$(resolve_vera)" || { error_msg "vera dispatcher not found (dev sibling, installed layout, or PATH)."; return 1; }

  # --- Scratch + isolation scaffolding -------------------------------------
  # NOT local: the EXIT trap (full_cleanup) fires after this function returns,
  # so the vars it reads (scratch dir, volume mount point, attached device)
  # must outlive the function scope -- under `set -u` a local would be unbound
  # by the time the trap runs.
  FSCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/vera_selftest_full.XXXXXX")"
  # Canonicalize: $TMPDIR often ends in '/' (double slash) and /var is a symlink
  # to /private/var on macOS. veracrypt lists the mount point in its own
  # realpath-canonical form (/private/var/..., single slash); create/mount/
  # unmount and our assertions all compare against veracrypt's list by string,
  # so our HOME must already be in that same canonical form or every path match
  # misses (container never dismounts, unmount can't find it). `pwd -P` resolves
  # the symlink and collapses the doubled slash. In production $HOME is already
  # canonical, so this only matters for the temp-dir harness.
  FSCRATCH="$(cd "$FSCRATCH" && pwd -P)"
  FHOME="$FSCRATCH/home"
  FBIN="$FSCRATCH/bin"
  FUNISON="$FHOME/.unison"
  FVOL="vera-selftest-full-$$"
  FMOUNTPT="/Volumes/$FVOL"
  FDEV=""
  FDELETED=false   # set once the vera delete stage has run (EXIT trap reads it)
  FFROM_MADE=false     # stage 7 created its container file
  FFROM_DELETED=false  # stage 7's vera delete succeeded
  mkdir -p "$FHOME" "$FBIN" "$FUNISON"

  # A throwaway password: kept in a shell variable only, forwarded to veracrypt
  # via --stdin, never written to disk or a command line.
  FPW="vera-selftest-$$-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"

  # dscl mock: pin vera sync's canonical_home_local() to the temp HOME so the
  # real user record (and real home) is never a sync source. veracrypt is NOT
  # mocked here -- the whole point of --full is the real tool.
  cat > "$FBIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $FHOME" ;;
  *) exit 0 ;;
esac
MOCK
  chmod +x "$FBIN/dscl"

  local FPATH="$FBIN:$PATH"

  # The container's decrypted mount point (localhost mode uses HOME as base).
  local INTERNAL="$FHOME/mount/smoke/smoke"   # <base>/mount/<name>/<name>
  local SYMLINK="$FHOME/smoke"                # <base>/<name> -> INTERNAL
  local CONTAINER_FILE="$FHOME/volume/smoke"

  full_cleanup() {
    if [ "$KEEP" = true ]; then
      echo
      echo "--keep: retained scratch at $FSCRATCH"
      echo "        (vera delete stage skipped; if the container is still mounted, unmount with:"
      echo "         sudo veracrypt --text --dismount \"$FHOME/mount/smoke\""
      echo "         sudo veracrypt --text --dismount \"$FHOME/mount/fromsmoke\")"
      return
    fi
    # Same fallback for the stage 7 (create --from) container.
    if [ "$FFROM_DELETED" != true ] && \
       veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/fromsmoke"; then
      sudo -n veracrypt --text --dismount "$FHOME/mount/fromsmoke" >/dev/null 2>&1 || true
    fi
    # Fallback only: a run that failed before the vera delete stage (or
    # whose delete failed) leaves the container for hand cleanup. After a
    # successful vera delete the container is gone and the trap does not act
    # on it again; it only detaches the SSD image and removes the scratch.
    # Best-effort dismount of OUR container only (never a bare dismount-all,
    # which would tear down the operator's real mounts).
    if [ "$FDELETED" != true ] && \
       veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke"; then
      sudo -n veracrypt --text --dismount "$FHOME/mount/smoke" >/dev/null 2>&1 || true
    fi
    if [ -n "$FDEV" ]; then
      hdiutil detach "$FDEV" -force >/dev/null 2>&1 || \
        hdiutil detach "$FMOUNTPT" -force >/dev/null 2>&1 || true
    elif [ -d "$FMOUNTPT" ]; then
      hdiutil detach "$FMOUNTPT" -force >/dev/null 2>&1 || true
    fi
    rm -rf "$FSCRATCH"
  }
  trap full_cleanup EXIT

  local fails=0
  fcheck() {  # cond-desc: prints PASS/FAIL, bumps fails
    if [ "$1" = "0" ]; then echo "PASS: $2"; else echo "FAIL: $2"; fails=$((fails+1)); fi
  }

  echo "vera selftest --full: driving real create -> mount -> sync -> unmount -> delete, then create --from"
  echo "  scratch HOME: $FHOME"
  echo "  containers:   smoke (10M), fromsmoke (sized from a small tree, about 65M)"
  echo

  # --- Stage 1: create -----------------------------------------------------
  echo "== Stage 1: vera create -s 10M --stdin smoke =="
  printf '%s\n' "$FPW" | HOME="$FHOME" PATH="$FPATH" "$VERA" create -s 10M --stdin smoke
  local rc=$?
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera create exited $rc (want 0)"
  fcheck "$([ -f "$CONTAINER_FILE" ] && echo 0 || echo 1)" "container file present at \$HOME/volume/smoke"
  # A plain create ends mounted and linked at ~/<name>.
  fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke" && echo 0 || echo 1)" \
         "create left the container mounted at \$HOME/mount/smoke"
  fcheck "$([ -L "$SYMLINK" ] && [ "$(readlink "$SYMLINK")" = "$INTERNAL" ] && echo 0 || echo 1)" \
         "create linked \$HOME/smoke to the container's root"
  if [ "$fails" -ne 0 ]; then echo; echo "vera selftest --full: create stage failed; aborting."; return 1; fi
  echo

  # --- Stage 2: unmount, then mount (localhost) ----------------------------
  # Dismount what create left mounted, so vera mount meets an unmounted
  # container and the link create made.
  echo "== Stage 2: vera unmount, then vera mount --stdin (localhost) =="
  HOME="$FHOME" PATH="$FPATH" "$VERA" unmount
  rc=$?
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera unmount after create exited $rc (want 0)"
  printf '%s\n' "$FPW" | HOME="$FHOME" PATH="$FPATH" "$VERA" mount --stdin
  rc=$?
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera mount exited $rc (want 0)"
  fcheck "$([ -L "$SYMLINK" ] && echo 0 || echo 1)" "\$HOME/smoke is a symlink (mount layout)"
  fcheck "$([ -d "$INTERNAL" ] && echo 0 || echo 1)" "symlink resolves to decrypted internal dir"
  fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke" && echo 0 || echo 1)" \
         "container listed as mounted at \$HOME/mount/smoke"
  if [ ! -d "$INTERNAL" ]; then echo; echo "vera selftest --full: mount stage failed; aborting."; return 1; fi
  echo

  # --- Stage 3: sync synthetic data out of the real container --------------
  echo "== Stage 3: vera sync (live unison, real container) =="
  # Seed synthetic content INTO the decrypted container, including paths the
  # seeded vera-sync.prf must ignore. Writing here also proves the container is
  # a real, user-writable filesystem.
  mkdir -p "$INTERNAL/nested" "$INTERNAL/.worktrees" "$INTERNAL/.svn"
  printf 'vera-selftest payload\n' > "$INTERNAL/keep.txt"
  printf 'nested payload\n'        > "$INTERNAL/nested/keep2.txt"
  printf 'per-machine junk\n'      > "$INTERNAL/.worktrees/junk.txt"
  printf '\0\0\0'                  > "$INTERNAL/.DS_Store"
  printf 'resource fork\n'         > "$INTERNAL/._hidden"
  printf 'unison log line\n'       > "$INTERNAL/unison.log"
  printf 'svn meta\n'              > "$INTERNAL/.svn/entries"

  # Throwaway disk image as the "SSD" sync destination.
  local FDMG="$FSCRATCH/ssd.dmg"
  if ! hdiutil create -size 50m -fs APFS -volname "$FVOL" -quiet "$FDMG"; then
    fcheck 1 "hdiutil create throwaway SSD image"
    echo; echo "vera selftest --full: could not provision sync destination; aborting."; return 1
  fi
  local ATTACH_OUT
  ATTACH_OUT="$(hdiutil attach -nobrowse "$FDMG" 2>&1)" || {
    fcheck 1 "hdiutil attach throwaway SSD image"; echo "$ATTACH_OUT" >&2
    echo; echo "vera selftest --full: could not attach sync destination; aborting."; return 1; }
  FDEV="$(printf '%s\n' "$ATTACH_OUT" | awk 'NR==1{print $1}')"

  # Sync the mounted container's contents ($HOME/smoke) to the SSD via -d
  # (an additional dir, exempt from the VC symlink check). The SSD side is a
  # plain directory, so since v3.0.0 the name needs --plain-peer (the consent
  # to write decrypted content to plaintext); the state stays in the
  # container's own state directory, which vera mount created. `yes` answers
  # unison's first-run confirmations without changing vera sync's own flags.
  local sync_out
  sync_out="$(yes | HOME="$FHOME" PATH="$FPATH" UNISON="$FUNISON" \
    "$VERA" sync -d smoke --plain-peer smoke "$FVOL" 2>&1)"
  rc=$?
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera sync exited $rc (want 0)"

  local DEST="$FMOUNTPT/smoke"
  fcheck "$([ -f "$DEST/keep.txt" ] && echo 0 || echo 1)" "transferred keep.txt"
  fcheck "$([ -f "$DEST/nested/keep2.txt" ] && echo 0 || echo 1)" "transferred nested/keep2.txt"
  if [ -f "$DEST/keep.txt" ] && [ "$(cat "$DEST/keep.txt")" = "vera-selftest payload" ]; then
    fcheck 0 "keep.txt payload matches"
  else
    fcheck 1 "keep.txt payload matches"
  fi
  fcheck "$([ ! -e "$DEST/.worktrees" ] && echo 0 || echo 1)" "ignored .worktrees/"
  fcheck "$([ ! -e "$DEST/.DS_Store" ] && echo 0 || echo 1)" "ignored .DS_Store"
  fcheck "$([ ! -e "$DEST/._hidden" ] && echo 0 || echo 1)" "ignored ._hidden (Name ._*)"
  fcheck "$([ ! -e "$DEST/unison.log" ] && echo 0 || echo 1)" "ignored unison.log"
  fcheck "$([ ! -e "$DEST/.svn" ] && echo 0 || echo 1)" "ignored .svn/"
  if [ "$rc" -ne 0 ]; then echo "--- vera sync output ---"; echo "$sync_out"; echo "--- /vera sync output ---"; fi
  echo

  # --- Stage 4: unmount (localhost) ----------------------------------------
  echo "== Stage 4: vera unmount (localhost) =="
  HOME="$FHOME" PATH="$FPATH" "$VERA" unmount
  rc=$?
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera unmount exited $rc (want 0)"
  fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke" && echo 1 || echo 0)" \
         "container no longer mounted after unmount"
  fcheck "$([ -f "$CONTAINER_FILE" ] && echo 0 || echo 1)" "container file survives unmount"
  echo

  # --- Stage 5: remount, so the delete stage meets a mounted, synced --------
  # container (its dismount path and its peer report from real archive
  # headers both run).
  if [ "$KEEP" = true ]; then
    echo "== Stages 5-6: skipped (--keep: vera delete not run; the container is kept for inspection) =="
    echo
  else
    echo "== Stage 5: vera mount --stdin (remount for the delete stage) =="
    printf '%s\n' "$FPW" | HOME="$FHOME" PATH="$FPATH" "$VERA" mount --stdin
    rc=$?
    fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera mount (remount) exited $rc (want 0)"
    fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke" && echo 0 || echo 1)" \
           "container mounted again before delete"
    echo

    # --- Stage 6: vera delete (typed confirmation on stdin) ----------------
    # Retires the throwaway container the way an operator would: dismount
    # (targeted sudo), container file, mount dir, mount symlink. Runs in the
    # scratch HOME only, so it can never reach the operator's containers.
    echo "== Stage 6: vera delete smoke (typed confirmation on stdin) =="
    local del_out
    del_out="$(printf 'smoke\n' | HOME="$FHOME" PATH="$FPATH" "$VERA" delete smoke 2>&1)"
    rc=$?
    printf '%s\n' "$del_out"
    # A successful delete has removed the container; the EXIT trap must not
    # act on it again (its hand cleanup is only the fallback for a run that
    # fails before this stage, or whose delete failed).
    [ "$rc" -eq 0 ] && FDELETED=true
    fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera delete exited $rc (want 0)"
    fcheck "$(printf '%s\n' "$del_out" | grep -qx '  smoke: deleted' && echo 0 || echo 1)" \
           "delete summary says 'smoke: deleted'"
    fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/smoke" && echo 1 || echo 0)" \
           "container no longer mounted after delete"
    fcheck "$([ ! -e "$CONTAINER_FILE" ] && echo 0 || echo 1)" "container file gone (\$HOME/volume/smoke)"
    fcheck "$([ ! -e "$FHOME/mount/smoke" ] && echo 0 || echo 1)" "mount dir gone (\$HOME/mount/smoke)"
    fcheck "$([ ! -e "$SYMLINK" ] && [ ! -L "$SYMLINK" ] && echo 0 || echo 1)" "mount symlink gone (\$HOME/smoke)"
    echo
  fi

  # --- Stage 7: vera create --from (a second throwaway container) ----------
  # Builds a small tree outside the scratch HOME with the attributes the
  # copy promises to carry (mode, old mtime, xattr, hard link, symlink),
  # turns it into a container in one command, and checks the copy with
  # native tools rather than the command's own verify. Then retires it with
  # vera delete (skipped under --keep).
  echo "== Stage 7: vera create --from --stdin fromsmoke =="
  local FSRC="$FSCRATCH/src/fromsmoke"
  local FROOT="$FHOME/fromsmoke"             # <base>/<name> -> mounted root
  local FFILE="$FHOME/volume/fromsmoke"
  mkdir -p "$FSRC/sub/deep"
  printf 'from payload\n' > "$FSRC/a.txt"
  chmod 640 "$FSRC/a.txt"
  printf 'old\n' > "$FSRC/sub/old.txt"
  touch -t 202001020304.05 "$FSRC/sub/old.txt"
  xattr -w user.vera.selftest kept "$FSRC/a.txt"
  ln "$FSRC/a.txt" "$FSRC/sub/deep/a_hard"
  ln -s ../a.txt "$FSRC/sub/rel_link"
  local src_sig
  src_sig="$(cd "$FSRC" && find . -exec stat -f '%N %Sp %z %m %i' {} + | LC_ALL=C sort)"

  local from_out
  from_out="$(printf '%s\n' "$FPW" | HOME="$FHOME" PATH="$FPATH" "$VERA" create --from "$FSRC" --stdin 2>&1)"
  rc=$?
  [ -f "$FFILE" ] && FFROM_MADE=true
  fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera create --from exited $rc (want 0)"
  fcheck "$(veracrypt --text --list 2>/dev/null | grep -q "$FHOME/mount/fromsmoke" && echo 0 || echo 1)" \
         "container listed as mounted at \$HOME/mount/fromsmoke"
  fcheck "$([ "$(readlink "$FROOT" 2>/dev/null)" = "$FHOME/mount/fromsmoke/fromsmoke" ] && echo 0 || echo 1)" \
         "\$HOME/fromsmoke links to the container root (name from the tree)"
  fcheck "$([ -d "$FHOME/mount/fromsmoke/.unison" ] && echo 0 || echo 1)" "state dir created"
  fcheck "$([ "$(cat "$FROOT/a.txt" 2>/dev/null)" = "from payload" ] && echo 0 || echo 1)" "a.txt payload copied"
  fcheck "$([ "$(stat -f %Lp "$FROOT/a.txt" 2>/dev/null)" = 640 ] && echo 0 || echo 1)" "a.txt mode 640 kept"
  fcheck "$([ "$(stat -f %m "$FROOT/sub/old.txt" 2>/dev/null)" = "$(stat -f %m "$FSRC/sub/old.txt")" ] && echo 0 || echo 1)" \
         "sub/old.txt mtime kept"
  fcheck "$([ "$(xattr -p user.vera.selftest "$FROOT/a.txt" 2>/dev/null)" = kept ] && echo 0 || echo 1)" \
         "extended attribute kept"
  fcheck "$([ -f "$FROOT/sub/deep/a_hard" ] && \
            [ "$(stat -f %i "$FROOT/sub/deep/a_hard")" = "$(stat -f %i "$FROOT/a.txt")" ] && echo 0 || echo 1)" \
         "hard link kept (one inode)"
  fcheck "$([ -L "$FROOT/sub/rel_link" ] && [ "$(readlink "$FROOT/sub/rel_link")" = ../a.txt ] && echo 0 || echo 1)" \
         "relative symlink kept as a link"
  fcheck "$([ "$(cd "$FSRC" && find . -exec stat -f '%N %Sp %z %m %i' {} + | LC_ALL=C sort)" = "$src_sig" ] && echo 0 || echo 1)" \
         "source tree unchanged"
  if [ "$rc" -ne 0 ]; then echo "--- vera create --from output ---"; echo "$from_out"; echo "--- /vera create --from output ---"; fi

  if [ "$KEEP" = true ]; then
    echo "   (--keep: fromsmoke is left mounted; vera delete not run)"
  elif [ "$FFROM_MADE" = true ]; then
    del_out="$(printf 'fromsmoke\n' | HOME="$FHOME" PATH="$FPATH" "$VERA" delete fromsmoke 2>&1)"
    rc=$?
    [ "$rc" -eq 0 ] && FFROM_DELETED=true
    fcheck "$([ "$rc" -eq 0 ] && echo 0 || echo 1)" "vera delete fromsmoke exited $rc (want 0)"
    fcheck "$([ ! -e "$FFILE" ] && [ ! -e "$FHOME/mount/fromsmoke" ] && [ ! -L "$FROOT" ] && echo 0 || echo 1)" \
           "fromsmoke container file, mount dir and link gone"
    [ "$rc" -ne 0 ] && printf '%s\n' "$del_out"
  fi
  echo

  if [ "$fails" -eq 0 ]; then
    echo "All vera selftest --full checks PASS (real create/mount/sync/unmount/delete cycle, create --from)."
    return 0
  else
    echo "vera selftest --full: $fails check(s) FAILED."
    return 1
  fi
}

if [ "$FULL" = true ]; then
  run_full_pipeline
  exit $?
fi

resolve_vera_sync() {
  if [ -n "${VERA_SYNC_BIN:-}" ]; then printf '%s\n' "$VERA_SYNC_BIN"; return; fi
  if [ -x "$SELF_DIR/sync" ]; then printf '%s\n' "$SELF_DIR/sync"; return; fi
  if [ -f "$SELF_DIR/sync_volumes.sh" ]; then printf '%s\n' "$SELF_DIR/sync_volumes.sh"; return; fi
  return 1
}
VERA_SYNC="$(resolve_vera_sync)" || {
  error_msg "vera sync implementation not found (looked for VERA_SYNC_BIN, libexec/sync sibling, and source-tree sync_volumes.sh)."
  exit 1
}

# --- Prerequisites ----------------------------------------------------------
command -v unison >/dev/null 2>&1 || { error_msg "unison not found on PATH (required for the live sync)."; exit 1; }
command -v hdiutil >/dev/null 2>&1 || { error_msg "hdiutil not found on PATH (macOS-only self-test)."; exit 1; }

# --- Scratch + isolation scaffolding ----------------------------------------
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/vera_selftest.XXXXXX")"
# Canonical form (/var -> /private/var, no doubled slash): the mocked
# veracrypt list and dscl answer use this path verbatim, and vera sync matches
# mount points against them by string.
SCRATCH="$(cd "$SCRATCH" && pwd -P)"
TEST_HOME="$SCRATCH/home"
TEST_BIN="$SCRATCH/bin"
UNISON_DIR="$TEST_HOME/.unison"
DMG="$SCRATCH/ssd.dmg"
VOL="vera-selftest-$$"
MOUNT_POINT="/Volumes/$VOL"
DEV=""

cleanup() {
  if [ "$KEEP" = true ]; then
    echo
    echo "--keep: retained scratch at $SCRATCH"
    echo "        volume still attached at $MOUNT_POINT"
    return
  fi
  if [ -n "$DEV" ]; then
    hdiutil detach "$DEV" -force >/dev/null 2>&1 || \
      hdiutil detach "$MOUNT_POINT" -force >/dev/null 2>&1 || true
  elif [ -d "$MOUNT_POINT" ]; then
    hdiutil detach "$MOUNT_POINT" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

mkdir -p "$TEST_HOME" "$TEST_BIN" "$UNISON_DIR"

# Mock dscl: pin canonical_home_local() to the temp HOME so the real user
# record (and the real home dir) is never a sync source.
cat > "$TEST_BIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $TEST_HOME" ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$TEST_BIN/dscl"

# Synthetic state vault: the layout `vera mount` leaves for a mounted vault
# ($HOME/vera-state -> $HOME/mount/vera-state/vera-state, state directory
# $HOME/mount/vera-state/.unison), as plain directories. No encryption is
# involved; it satisfies vera sync's placement rule for a plain side.
VAULT_MOUNT="$TEST_HOME/mount/vera-state"
VAULT_STATE="$VAULT_MOUNT/.unison"
mkdir -p "$VAULT_MOUNT/vera-state" "$VAULT_STATE" "$TEST_HOME/volume"
: > "$TEST_HOME/volume/vera-state"
ln -s "$VAULT_MOUNT/vera-state" "$TEST_HOME/vera-state"

# Mock veracrypt: list only the synthetic vault (never synced), so no real
# mounted container can become a sync source.
cat > "$TEST_BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *--list*) echo "1: $TEST_HOME/volume/vera-state /dev/disk99 $VAULT_MOUNT" ;;
esac
exit 0
MOCK
chmod +x "$TEST_BIN/veracrypt"

# --- Synthetic dataset (the ONLY sync source) -------------------------------
SRC="$TEST_HOME/smoketest"
mkdir -p "$SRC/nested" "$SRC/.worktrees" "$SRC/.svn" \
         "$SRC/.venv-dev" "$SRC/node_modules" "$SRC/__pycache__" "$SRC/proj/.git"
printf 'vera-selftest payload\n' > "$SRC/keep.txt"
printf 'nested payload\n'        > "$SRC/nested/keep2.txt"
printf 'per-machine junk\n'      > "$SRC/.worktrees/junk.txt"
printf '\0\0\0'                  > "$SRC/.DS_Store"
printf 'resource fork\n'         > "$SRC/._hidden"
printf 'unison log line\n'       > "$SRC/unison.log"
printf 'svn meta\n'              > "$SRC/.svn/entries"
# Later baseline additions. These assert the shipped baseline, so
# they are the post-install evidence that a release which CHANGED the
# baseline actually delivered it -- the one thing an install can check that
# a source-tree test cannot.
printf 'hardcoded interpreter path\n' > "$SRC/.venv-dev/pyvenv.cfg"
printf 'dependency tree\n'            > "$SRC/node_modules/pkg.json"
printf 'cached bytecode\n'            > "$SRC/__pycache__/m.cpython-313.pyc"
printf 'loose legacy bytecode\n'      > "$SRC/proj/legacy.pyc"
printf 'repo metadata\n'              > "$SRC/proj/.git/config"
printf 'tracked source\n'             > "$SRC/proj/src.py"

# --- Throwaway disk image as the "SSD" --------------------------------------
if ! hdiutil create -size 50m -fs APFS -volname "$VOL" -quiet "$DMG"; then
  error_msg "hdiutil create failed; cannot provision the throwaway SSD image."
  exit 1
fi
ATTACH_OUT="$(hdiutil attach -nobrowse "$DMG" 2>&1)" || {
  error_msg "hdiutil attach failed:"; echo "$ATTACH_OUT" >&2; exit 1;
}
DEV="$(printf '%s\n' "$ATTACH_OUT" | awk 'NR==1{print $1}')"
if [ ! -d "$MOUNT_POINT" ]; then
  error_msg "throwaway volume did not mount at expected path '$MOUNT_POINT'."
  echo "$ATTACH_OUT" >&2
  exit 1
fi

# --- Drive the real vera sync (live unison) ---------------------------------
# On a first sync unison emits a one-time "no archive files ... press return to
# continue" notice and a final "proceed with propagating updates?" prompt. A
# real user answers both interactively; feed `yes` so the unattended smoke
# confirms them without altering vera sync's own flags. `$?` after a pipeline
# is the last stage (vera sync), so sync_rc is vera sync's exit code.
echo "vera selftest: driving '$VERA_SYNC' (SSD mode, live unison) ..."
sync_out="$(yes | PATH="$TEST_BIN:$PATH" HOME="$TEST_HOME" UNISON="$UNISON_DIR" \
  "$VERA_SYNC" -d smoketest "$VOL" 2>&1)"
sync_rc=$?

DEST="$MOUNT_POINT/smoketest"

fails=0
check_present() {  # path human-label
  if [ -e "$1" ]; then echo "PASS: transferred  $2"; else echo "FAIL: missing      $2"; fails=$((fails+1)); fi
}
check_absent() {   # path human-label
  if [ ! -e "$1" ]; then echo "PASS: ignored      $2"; else echo "FAIL: leaked        $2"; fails=$((fails+1)); fi
}

if [ "$sync_rc" -ne 0 ]; then
  echo "FAIL: vera sync exited $sync_rc (want 0)"
  echo "--- vera sync output ---"
  echo "$sync_out"
  echo "--- /vera sync output ---"
  fails=$((fails+1))
fi

# Real content must transfer.
check_present "$DEST/keep.txt"          "keep.txt"
check_present "$DEST/nested/keep2.txt"  "nested/keep2.txt"
if [ -f "$DEST/keep.txt" ] && [ "$(cat "$DEST/keep.txt")" = "vera-selftest payload" ]; then
  echo "PASS: content ok   keep.txt payload matches"
else
  echo "FAIL: content bad  keep.txt payload mismatch"; fails=$((fails+1))
fi

# Seeded-ignore paths must NOT transfer (the seeded-ignore property, verified live).
check_absent "$DEST/.worktrees"  ".worktrees/"
check_absent "$DEST/.DS_Store"   ".DS_Store"
check_absent "$DEST/._hidden"    "._hidden  (Name ._*)"
check_absent "$DEST/unison.log"  "unison.log"
check_absent "$DEST/.svn"        ".svn/"
check_absent "$DEST/.venv-dev"   ".venv-dev/  (Name .venv*)"
check_absent "$DEST/node_modules" "node_modules/"
check_absent "$DEST/__pycache__" "__pycache__/"
check_absent "$DEST/proj/legacy.pyc" "proj/legacy.pyc  (Name *.pyc)"
check_absent "$DEST/proj/.git"   "proj/.git/  (.git floor)"
# The working tree still transfers, which is the .git floor's documented first limit:
# ignoring .git prevents object-store corruption, not the row-2 hazard.
check_present "$DEST/proj/src.py" "proj/src.py  (working tree still syncs -- .git floor limit 1)"

# Logging off by default. The log is written by the INITIATING side
# into its own unison dir, so this checks the harness's unison dir rather
# than the destination.
check_absent "$UNISON_DIR/unison.log" "no unison.log written  (log = false)"
check_absent "$VAULT_STATE/unison.log" "no unison.log in the vault  (log = false)"

# Since v3.0.0 a plain side's unison state lives in the node's state vault,
# never in the plaintext unison directory.
if ls "$VAULT_STATE"/ar* >/dev/null 2>&1; then
  echo "PASS: placed       archive in the state vault"
else
  echo "FAIL: placed       no archive in the state vault"; fails=$((fails+1))
fi
if ls "$UNISON_DIR"/ar* >/dev/null 2>&1; then
  echo "FAIL: plaintext    archive written to the plaintext unison dir"; fails=$((fails+1))
else
  echo "PASS: plaintext    no archive in the plaintext unison dir"
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "All vera selftest checks PASS (live unison honoured the seeded ignores)."
  exit 0
else
  echo "vera selftest: $fails check(s) FAILED."
  [ "$sync_rc" -eq 0 ] && { echo "--- vera sync output ---"; echo "$sync_out"; }
  exit 1
fi
