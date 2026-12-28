#!/usr/bin/env bash
# Read whether this host is lent to Firstmate, or ask it to stop lent work.
#
# Usage:
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-host-availability.sh status
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-host-availability.sh yield
#   bin/fm-on.sh <secondmate-id|ssh-alias> fm-host-availability.sh load
#
# status  Print the host's state line and exit 0. A stale, broken, or unreadable
#         state prints "effective=closed reason=unknown"; a host with no
#         availability link prints "effective=open reason=not-gated".
# yield   Run the host's yield hook with no arguments and exit with its status.
#         Exits 1 when the host has no hook.
# load    Print the state line, then one line of what the host carries now:
#           load mem_available_kib=<n> load1=<n.nn> ids=<id>,<id>...
#         ids names the workers recorded in the route's home (FM_HOME) with no
#         PR handoff yet. A figure this host cannot read is left out.
#         bin/fm-offload.sh polls this.
#
# There is no verb that opens a host, and no argument reaches the hook, so a
# parent holding this route can only give the host back. Turning lending on
# belongs to the host's owner through the host's own controls.
#
# The remote entrypoint runs this command itself rather than through the remote
# job worker, so every verb answers while lent work is frozen or closed, and a
# frequent poll never preempts the home's reply listener.
# bin/fm-host-availability-lib.sh owns the paths, the state line, and the
# reading rule.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=bin/fm-host-availability-lib.sh
. "$SCRIPT_DIR/fm-host-availability-lib.sh"

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 64; }

# Read-only figures; an unreadable one is omitted rather than failing the verb.
print_load() {
  local proc=${FM_HOST_PROC_ROOT:-/proc} line key value rest out=load ids='' meta kind pr id
  if [ -r "$proc/meminfo" ]; then
    while read -r key value rest; do
      [ "$key" = MemAvailable: ] || continue
      out="$out mem_available_kib=$value"
      break
    done < "$proc/meminfo"
  fi
  if [ -r "$proc/loadavg" ]; then
    read -r value rest < "$proc/loadavg" || true
    [ -z "$value" ] || out="$out load1=$value"
  fi
  for meta in "${FM_HOME:-/nonexistent}"/state/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || continue
    kind='' pr=''
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in kind=*) kind=${line#*=} ;; pr=*) pr=${line#*=} ;; esac
    done < "$meta"
    [ "$kind" != secondmate ] && [ -z "$pr" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in *[!A-Za-z0-9._-]*) continue ;; esac
    ids="${ids:+$ids,}$id"
  done
  printf '%s ids=%s\n' "$out" "$ids"
}

[ "$#" -eq 1 ] || usage
case "$1" in
  status)
    fm_host_availability_read
    printf '%s\n' "$FM_HOST_AVAILABILITY_LINE"
    ;;
  load)
    fm_host_availability_read
    printf '%s\n' "$FM_HOST_AVAILABILITY_LINE"
    print_load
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
