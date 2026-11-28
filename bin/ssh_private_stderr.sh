#!/usr/bin/env bash
#
# ssh_private_stderr.sh -- the ssh `vera sync -r` hands to unison (-sshcmd).
# Installed as libexec/ssh-private-stderr. Not a vera subcommand.
#
# Why this exists: OpenSSH switches any of its stdin/stdout/stderr that is not
# a terminal to O_NONBLOCK. unison starts ssh with ssh's stderr inherited from
# unison itself, and vera sync merges unison's stderr into its stdout pipe, so
# that inherited stderr is the SAME open file description as unison's stdout.
# ssh therefore flips unison's stdout to non-blocking, and the next burst of
# reconciliation output that outruns the reader fails with EAGAIN, which
# unison's text UI reports as `Fatal error: exception Sys_blocked_io`.
#
# The fix: give ssh a private stderr pipe. ssh's set_nonblock() then lands on
# that pipe instead, and `cat` (which blocks normally) forwards ssh's
# diagnostics into the original stream, so nothing is lost or reordered
# relative to ssh's own output. All arguments go to ssh unchanged.
#
# Usage: ssh_private_stderr.sh [ssh arguments...]
#   (invoked by unison, never by hand; -h prints this text)

case "${1:-}" in
  -h|--help)
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    echo "Example: unison ... -sshcmd /path/to/ssh_private_stderr.sh ssh://host/dir"
    exit 0
    ;;
esac

exec 2> >(exec cat >&2)
exec ssh "$@"
