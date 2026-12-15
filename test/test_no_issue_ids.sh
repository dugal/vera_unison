#!/usr/bin/env bash
#
# test/test_no_issue_ids.sh -- no tracker ids in shipped files.
#
# Shipped code, tests and docs cite the reason for a line, not the tracker
# id behind it: the id belongs in the commit message, where `git blame`
# reaches it. Every id written into a shipped file is a line the publish
# scrub has to rewrite by hand at release time.
#
# This check fails on any tracker-id-shaped token (an uppercase prefix, a
# hyphen, digits) in a file the public view ships, as that view is built:
# paths listed under `private_paths:` in .publish.yaml are skipped,
# private-marked lines and blocks are skipped, CHANGELOG.md is read only
# from its `truncate:` boundary forward, and a trailing id tail on a
# CHANGELOG bullet is allowed (a `substitutions:` rule strips it at
# publish).
#
# Legacy lines are grandfathered: a line whose exact text is the line_text
# of an anchored edit in .publish/resolved-edits.json passes. Editing such
# a line drops it out of the grandfathered set, so the set only shrinks.
#
# The publish configuration never ships, so in the public view this check
# has nothing to read and SKIPs.
#
# Usage: test/test_no_issue_ids.sh [-h|--help]
#   Run from anywhere; exits 0 on pass or skip, 1 on any finding.
#   Example: sh test/test_no_issue_ids.sh

set -u

case "${1:-}" in
  -h|--help)
    sed -n '3,27p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

if [ ! -f .publish.yaml ] || ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "SKIP: test_no_issue_ids (no publish configuration or git checkout here)"
  exit 0
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: test_no_issue_ids (python3 not available)"
  exit 0
fi

LINT_PY=$(mktemp "${TMPDIR:-/tmp}/no_ids.XXXXXX")
trap 'rm -f "$LINT_PY"' EXIT

cat > "$LINT_PY" <<'PYEOF'
import json, os, re, subprocess, sys

# Same shape the publish leak detector flags.
ID_RE = re.compile(r"(?<![A-Za-z0-9])[A-Z][0-9A-Z]*-\d+[a-z]?(?![0-9A-Za-z])")
TAIL_RE = re.compile(r" \([A-Z][0-9A-Z]*-\d+(?:, [A-Z][0-9A-Z]*-\d+)*\)$")
LINE_RE = re.compile(r"(<!--\s*private\s*-->|(?:#|//)\s*private\s*$)")
START_RE = re.compile(r"(<!--\s*private-(?:start|begin)\s*-->|(?:#|//)\s*private-(?:start|begin)\s*$)")
END_RE = re.compile(r"(<!--\s*private-end\s*-->|(?:#|//)\s*private-end\s*$)")
HDR_RE = re.compile(r"^##\s*\[v?(\d+)\.(\d+)\.(\d+)\]")

def yaml_block(lines, key):
    """Items of a top-level `key:` block: `- value` or `- path: value`."""
    out, inside = [], False
    for raw in lines:
        if re.match(r"^%s:\s*$" % re.escape(key), raw):
            inside = True
            continue
        if inside:
            if raw and not raw[0].isspace() and not raw.startswith("#"):
                break
            out.append(raw)
    return out

cfg = open(".publish.yaml").read().splitlines()
private = []
for raw in yaml_block(cfg, "private_paths"):
    m = re.match(r"^\s*-\s*(\S+)", raw)
    if m:
        private.append(m.group(1))
private += [".publish.yaml", ".publish/"]

keep_from = None
for raw in yaml_block(cfg, "truncate"):
    m = re.search(r"keep_from:\s*v?(\d+)\.(\d+)\.(\d+)", raw)
    if m:
        keep_from = tuple(int(x) for x in m.groups())

def is_private(path):
    for p in private:
        if p.endswith("/") and path.startswith(p):
            return True
        if path == p:
            return True
    return False

allowed = set()
try:
    edits = json.load(open(".publish/resolved-edits.json"))["edits"]
    for e in edits:
        if e.get("line_text") is not None:
            allowed.add((e["path"], e["line_text"]))
except FileNotFoundError:
    pass

files = subprocess.run(["git", "ls-files", "-z"], capture_output=True,
                       check=True).stdout.decode().split("\0")
findings = []
for path in files:
    if not path or is_private(path) or not os.path.isfile(path):
        continue
    try:
        text = open(path, encoding="utf-8").read()
    except (UnicodeDecodeError, OSError):
        continue
    in_block = False
    for n, line in enumerate(text.split("\n"), 1):
        if START_RE.search(line):
            in_block = True
            continue
        if in_block:
            if END_RE.search(line):
                in_block = False
            continue
        if LINE_RE.search(line):
            continue
        check = line
        if path == "CHANGELOG.md":
            m = HDR_RE.match(line)
            if m and keep_from and tuple(int(x) for x in m.groups()) < keep_from:
                break
            check = TAIL_RE.sub("", line)
        if not ID_RE.search(check):
            continue
        if (path, line) in allowed or (path, check) in allowed:
            continue
        findings.append("%s:%d: %s" % (path, n, line.strip()[:160]))

if findings:
    print("FAIL: tracker ids in shipped files (cite the reason instead; the id")
    print("      belongs in the commit message):")
    for f in findings:
        print("  " + f)
    sys.exit(1)
print("PASS: no new tracker ids in shipped files")
PYEOF

python3 -I "$LINT_PY"
