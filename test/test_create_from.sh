#!/usr/bin/env bash
# Test for vera create --from <path>, against mocks.
#
# veracrypt, sudo and df are PATH-injected stubs written into a scratch
# dir: the veracrypt mock's --mount makes the mount point an ordinary
# directory, so the fill and verify run for real on the scratch filesystem
# (APFS) rather than inside a container. A ditto wrapper can damage the copy
# or fail outright, to drive the failure path. No sudo, no real veracrypt.
#
# COVERS: create.container
# COVERS: create.from-directory

set -u

# make test runs each test with `sh` (bash in POSIX mode), which cannot
# parse lib/common.sh. Re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Test vera create --from against mocks: refused forms and prechecks create
  nothing; --dry-run measures and changes nothing; a run copies, verifies,
  links and leaves the container mounted; --replace renames the original
  aside; a damaged or failed copy dismounts, keeps the container file,
  names vera delete and leaves the source untouched.
  Example: $0
EOF
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1
CREATE="$PROJECT_ROOT/bin/create_veracrypt.sh"

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }
check() {  # <label> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1 = $3"; else fail "$1: got '$2', want '$3'"; fi
}
contains() {  # <label> <output> <fixed string>
  if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1: no '$3' in:"; printf '%s\n' "$2" | sed 's/^/    /'; fi
}
absent() {  # <label> <path>
  if [ -e "$2" ] || [ -L "$2" ]; then fail "$1: '$2' exists"; else pass "$1"; fi
}

# Canonicalize the scratch HOME, or path string matches miss.
SCRATCH=$(cd "$(mktemp -d /tmp/vu158_cf.XXXX)" && pwd -P)
trap 'chmod -R u+rwx "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH"' EXIT
MOCKS="$SCRATCH/mocks"
mkdir -p "$MOCKS"
LOG="$SCRATCH/vc.log"
REAL_DITTO=$(command -v ditto)
REAL_DF=$(command -v df)

cat > "$MOCKS/veracrypt" <<'EOF'
#!/bin/bash
# --create <path>: make the file. --mount <file> <point>: make the point a
# directory. --dismount <point>: log. VU158_MOCK_FAIL=mount fails a mount.
mode=""; args=()
for a in "$@"; do
  case "$a" in
    --create|--mount|--dismount) mode="$a" ;;
    -*) ;;
    *) args+=("$a") ;;
  esac
done
echo "$mode ${args[*]}" >> "$VU158_LOG"
case "$mode" in
  --create) : > "${args[0]}" ;;
  --mount)
    [ "${VU158_MOCK_FAIL:-}" = mount ] && exit 1
    mkdir -p "${args[1]}" ;;
  --dismount) ;;
  *) exit 1 ;;
esac
EOF
cat > "$MOCKS/sudo" <<'EOF'
#!/bin/bash
exec "$@"
EOF
cat > "$MOCKS/df" <<EOF
#!/bin/bash
# VU158_DF_AVAIL_K overrides the free space everywhere; VU158_DF_MOUNT_K
# overrides it for paths under a mount dir only.
for p; do :; done
k=""
case "\$p" in */mount/*) k="\${VU158_DF_MOUNT_K:-}" ;; esac
[ -z "\$k" ] && k="\${VU158_DF_AVAIL_K:-}"
if [ -n "\$k" ]; then
  echo "Filesystem 1024-blocks Used Available Capacity Mounted"
  echo "/dev/mock 999999999 0 \$k 0% /"
  exit 0
fi
exec "$REAL_DF" "\$@"
EOF
cat > "$MOCKS/ditto" <<EOF
#!/bin/bash
# VU158_DITTO=fail exits 1 after copying; =damage removes one file from the
# copy (the verify must catch it).
"$REAL_DITTO" "\$@" || exit \$?
case "\${VU158_DITTO:-}" in
  fail) echo "ditto: mock failure" >&2; exit 1 ;;
  damage) rm -f "\$2/sub/b.txt" ;;
  slow) : > "\$VU158_LOG.copying"; sleep 3 ;;
esac
EOF
chmod +x "$MOCKS"/*
export PATH="$MOCKS:$PATH" VU158_LOG="$LOG"

# A fresh HOME per case.
new_home() {
  H="$SCRATCH/home.$1"
  mkdir -p "$H"
  : > "$LOG"
}
# A small tree with a subdir, a symlink, a hard link and an xattr.
make_tree() {
  mkdir -p "$1/sub"
  printf 'alpha\n' > "$1/a.txt"
  printf 'bravo\n' > "$1/sub/b.txt"
  ln "$1/a.txt" "$1/sub/a-link.txt"
  ln -s ../a.txt "$1/sub/sym"
  xattr -w com.example.vu158 hello "$1/a.txt"
}
run() {  # run the create script under the current $H; output in $OUT, rc in $RC
  OUT=$(HOME="$H" "$CREATE" "$@" 2>&1 </dev/null)
  RC=$?
}

echo "help"
OUT=$("$CREATE" --help); RC=$?
check "--help rc" "$RC" 0
contains "--help names --from" "$OUT" "--from <path>"

echo "refused forms and prechecks create nothing"
new_home refuse
make_tree "$H/src"
refuse() {  # <label> <expected message part> <args...>
  local label="$1" want="$2"; shift 2
  run "$@"
  if [ "$RC" -ne 0 ]; then pass "$label: rc $RC"; else fail "$label: rc 0"; fi
  contains "$label: message" "$OUT" "$want"
  absent "$label: no volume dir" "$H/volume"
}
refuse "--from with --vault" "cannot be combined with --vault" --from "$H/src" --vault
refuse "--clone without --on" "--clone <name> needs a destination" --clone foo bar
refuse "--from with --on" "--from <path> --on <target> is not supported yet" --from "$H/src" --on nas
refuse "host:name" "--from <host>:<name> is not supported yet" --from mini:notes
refuse "--replace without --from" "apply only with --from" -s 10M --replace foo
refuse "missing source" "is not a readable directory" --from "$H/nope"
refuse "source is a file" "is not a readable directory" --from "$H/src/a.txt"
mkdir -p "$H/volume" "$H/mount"
refuse_keep() {  # like refuse, but the volume dir exists already
  local label="$1" want="$2"; shift 2
  run "$@"
  if [ "$RC" -ne 0 ]; then pass "$label: rc $RC"; else fail "$label: rc 0"; fi
  contains "$label: message" "$OUT" "$want"
  check "$label: volume dir empty" "$(ls -A "$H/volume")" ""
}
refuse_keep "source holds ~/volume" "contains '$H/volume'" --from "$H"
refuse_keep "name with whitespace" "cannot be a container name" --from "$H/src" "my notes"
refuse_keep "name with a dot" "cannot be a container name" --from "$H/src" "my.notes"
refuse_keep "vault name" "reserved for the state vault" --from "$H/src" vera-state
: > "$H/volume/taken.hc"
run --from "$H/src" taken
check "existing container: rc" "$RC" 1
contains "existing container: message" "$OUT" "already exists"
check "existing container: nothing added" "$(ls -A "$H/volume")" "taken.hc"
rm -f "$H/volume/taken.hc"
mkdir "$H/other"
refuse_keep "~/<name> in use" "already in use" --from "$H/src" other
refuse_keep "~/<name> is the tree, no --replace" "Add --replace" --from "$H/src"
refuse_keep "--replace when ~/<name> is not the tree" "--replace applies only" --from "$H/src" --replace fresh
refuse_keep "-s smaller than the rule" "smaller than this tree needs" --from "$H/src" -s 10M fresh
refuse_keep "-s not a size" "is not a size" --from "$H/src" -s lots fresh
VU158_DF_AVAIL_K=1024 refuse_keep "not enough free space" "Not enough free space" --from "$H/src" fresh
contains "free space shortfall is reported" "$OUT" "NOT enough"
mkdir -p "$H/fifo"; printf 'x\n' > "$H/fifo/ok"; mkfifo "$H/fifo/pipe"
refuse_keep "pre-scan: FIFO" "holds entries the copy cannot carry" --from "$H/fifo" fresh
contains "pre-scan lists the FIFO" "$OUT" "fifo	$H/fifo/pipe"
absent "no link after refusals" "$H/fresh"
check "veracrypt never called" "$(cat "$LOG")" ""

echo "--dry-run measures and changes nothing"
new_home dry
make_tree "$H/w/proj"
run --dry-run --from "$H/w/proj/"
check "dry-run rc" "$RC" 0
contains "dry-run prints the need" "$OUT" "Need:"
contains "dry-run prints the rule size" "$OUT" "Container size:  65M (the larger of need x 1.25 and need + 64M)"
contains "dry-run prints the free-space result" "$OUT" ", enough"
contains "dry-run prints the copy plan" "$OUT" "copy     $H/w/proj/ -> $H/mount/proj/proj"
contains "dry-run says nothing changed" "$OUT" "Dry run: nothing was changed."
absent "dry-run: no volume dir" "$H/volume"
absent "dry-run: no mount dir" "$H/mount"
check "dry-run: veracrypt never called" "$(cat "$LOG")" ""

echo "a run copies, verifies, links and stays mounted"
new_home ok
make_tree "$H/work/notes"
before=$(ls -lR "$H/work/notes" | shasum)
run --from "$H/work/notes/" --checksum
check "rc" "$RC" 0
[ "$RC" -eq 0 ] || printf '%s\n' "$OUT" | sed 's/^/    /'
contains "create got the rule size" "$(cat "$LOG")" "--create $H/volume/notes"
check "container file" "$([ -f "$H/volume/notes" ] && echo yes)" yes
check "link" "$(readlink "$H/notes")" "$H/mount/notes/notes"
check "state dir" "$([ -d "$H/mount/notes/.unison" ] && echo yes)" yes
check "copied file" "$(cat "$H/notes/sub/b.txt" 2>/dev/null)" "bravo"
check "hard link kept" "$(stat -f %i "$H/notes/a.txt")" "$(stat -f %i "$H/notes/sub/a-link.txt")"
check "symlink kept" "$(readlink "$H/notes/sub/sym")" "../a.txt"
check "xattr kept" "$(xattr -p com.example.vu158 "$H/notes/a.txt" 2>/dev/null)" "hello"
check "no verify work files left" "$(ls -A "$H/mount/notes" | tr '\n' ' ')" ".unison notes "
check "not dismounted" "$(grep -c -- --dismount "$LOG")" 0
check "source unchanged" "$(ls -lR "$H/work/notes" | shasum)" "$before"
contains "says it starts with no sync history" "$OUT" "no sync history"

echo "--replace renames the original aside"
new_home replace
make_tree "$H/notes"
run --from "$H/notes" --replace
check "rc" "$RC" 0
[ "$RC" -eq 0 ] || printf '%s\n' "$OUT" | sed 's/^/    /'
check "link replaces the tree" "$(readlink "$H/notes")" "$H/mount/notes/notes"
check "original renamed aside" "$(cat "$H/notes.pre-vera/a.txt" 2>/dev/null)" "alpha"
contains "names the aside path" "$OUT" "$H/notes.pre-vera"

echo "-s at least the rule is used as given"
new_home size
make_tree "$H/src"
run --from "$H/src" -s 1G big
check "rc" "$RC" 0
contains "create got -s" "$OUT" "Container size:  1G (-s)"

fail_case() {  # <label> <env assignment or empty> <expected message part>
  local label="$1" envset="$2" want="$3"
  new_home "fail.$label"
  make_tree "$H/notes"
  local before
  before=$(ls -lR "$H/notes" | shasum)
  OUT=$(env $envset HOME="$H" "$CREATE" --from "$H/notes" --replace 2>&1 </dev/null)
  RC=$?
  if [ "$RC" -ne 0 ]; then pass "$label: rc $RC"; else fail "$label: rc 0"; fi
  contains "$label: reason" "$OUT" "$want"
  contains "$label: names vera delete" "$OUT" "vera delete notes"
  contains "$label: says the source was not changed" "$OUT" "was not changed"
  check "$label: container file kept" "$([ -f "$H/volume/notes" ] && echo yes)" yes
  check "$label: dismounted" "$(grep -c -- "--dismount $H/mount/notes" "$LOG")" 1
  check "$label: source untouched, still a directory" "$([ -d "$H/notes" ] && [ ! -L "$H/notes" ] && echo yes)" yes
  check "$label: source contents unchanged" "$(ls -lR "$H/notes" | shasum)" "$before"
  absent "$label: nothing renamed aside" "$H/notes.pre-vera"
}
echo "a damaged copy fails the verify"
fail_case damage VU158_DITTO=damage "The copy does not match"
contains "damage: lists the missing file" "$OUT" "missing	./sub/b.txt"
echo "a failed ditto"
fail_case ditto VU158_DITTO=fail "The copy did not finish"
echo "too little room inside the new container"
fail_case room VU158_DF_MOUNT_K=1 "less than the"

echo "an interrupt during the copy (TERM)"
new_home term
make_tree "$H/notes"
VU158_DITTO=slow HOME="$H" "$CREATE" --from "$H/notes" --replace > "$SCRATCH/term.out" 2>&1 </dev/null &
pid=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [ -e "$LOG.copying" ] && break; sleep 0.5; done
kill -TERM "$pid"
wait "$pid"; RC=$?
rm -f "$LOG.copying"
OUT=$(cat "$SCRATCH/term.out")
if [ "$RC" -ne 0 ]; then pass "term: rc $RC"; else fail "term: rc 0"; fi
contains "term: says interrupted" "$OUT" "Interrupted."
contains "term: names vera delete" "$OUT" "vera delete notes"
check "term: dismounted" "$(grep -c -- --dismount "$LOG")" 1
check "term: source untouched" "$([ -d "$H/notes" ] && [ ! -L "$H/notes" ] && echo yes)" yes
absent "term: nothing renamed aside" "$H/notes.pre-vera"

echo "a failed mount does not dismount"
new_home mountfail
make_tree "$H/notes"
OUT=$(VU158_MOCK_FAIL=mount HOME="$H" "$CREATE" --from "$H/notes" --replace 2>&1 </dev/null); RC=$?
if [ "$RC" -ne 0 ]; then pass "mount failure: rc $RC"; else fail "mount failure: rc 0"; fi
contains "mount failure: reason" "$OUT" "could not mount"
check "mount failure: no dismount" "$(grep -c -- --dismount "$LOG")" 0
check "mount failure: source untouched" "$([ -d "$H/notes" ] && [ ! -L "$H/notes" ] && echo yes)" yes

echo "plain create ends like --from; --unmount dismounts"
new_home plain
run -s 10M plain
check "plain create rc" "$RC" 0
check "plain create does not dismount" "$(grep -c -- --dismount "$LOG")" 0
check "plain create links" "$(readlink "$H/plain")" "$H/mount/plain/plain"
new_home plainu
run -s 10M plainu --unmount
check "plain create --unmount rc" "$RC" 0
check "plain create --unmount dismounts" "$(grep -c -- --dismount "$LOG")" 1
absent "plain create --unmount makes no link" "$H/plainu"

if [ "$FAILED" -ne 0 ]; then
  echo "test_create_from: FAILED"
  exit 1
fi
echo "Test passed: vera create --from."
