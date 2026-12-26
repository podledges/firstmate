#!/usr/bin/env bash
# Read whether this host is lent to Firstmate, or ask it to stop lent work.
#
# Usage:
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-host-availability.sh status
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-host-availability.sh yield
#
# status  Print the host's state line and exit 0. A stale, broken, or unreadable
#         state prints "effective=closed reason=unknown"; a host with no
#         availability link prints "effective=open reason=not-gated".
# yield   Run the host's yield hook with no arguments and exit with its status.
#         Exits 1 when the host has no hook.
#
# There is no verb that opens a host, and no argument reaches the hook, so a
# parent holding this route can only give the host back. Turning lending on
# belongs to the host's owner through the host's own controls.
#
# The remote entrypoint runs this command itself rather than through the remote
# job worker, so both verbs answer while lent work is frozen or closed.
# bin/fm-host-availability-lib.sh owns the paths, the state line, and the
# reading rule.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=bin/fm-host-availability-lib.sh
. "$SCRIPT_DIR/fm-host-availability-lib.sh"

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 64; }

[ "$#" -eq 1 ] || usage
case "$1" in
  status)
    fm_host_availability_read
    printf '%s\n' "$FM_HOST_AVAILABILITY_LINE"
    ;;
  yield)
    HOOK=$(fm_host_yield_hook)
    if [ ! -f "$HOOK" ] || [ ! -x "$HOOK" ]; then
      printf 'error: this host has no yield hook at %s\n' "$HOOK" >&2
      exit 1
    fi
    exec "$HOOK" < /dev/null
    ;;
  *) usage ;;
esac
