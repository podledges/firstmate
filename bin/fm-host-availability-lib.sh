#!/usr/bin/env bash
# fm-host-availability-lib.sh - whether a remote host is lent to Firstmate now.
#
# A host's owner can lend it and take it back at any moment. Such a host
# publishes one state line through a host-local link, and this library owns both
# halves of what Firstmate does with it. Source it; it has no side effects.
#
# ON THE REMOTE HOST (bin/fm-remote-entrypoint.sh, bin/fm-host-availability.sh)
#
#   /etc/firstmate/host-availability  the state line. Absent means the host is
#                                     not gated and everything runs as before.
#   /etc/firstmate/host-yield         optional executable that asks the host to
#                                     stop lent work now. It is always run with
#                                     no arguments.
#
# The state line is one line of space-separated key=value words, with values
# limited to a-z 0-9 . _ -, for example:
#
#   v=1 mode=lend effective=open reason=ok power=away since=1798268300 updated=1798268312
#
# Reading rule: a link that is present but dangling or unreadable, more than one
# line, a malformed or repeated word, v other than 1, an unknown effective
# value, or an updated stamp more than FM_HOST_AVAILABILITY_MAX_AGE seconds from
# now in either direction all read as effective=closed reason=unknown. A stamp
# from the future is refused too, because it would never go stale. Unknown keys
# are ignored. Only effective=open lets a command run.
#
# A refused command runs nothing, prints "host-unavailable: effective=<state>
# reason=<reason>" on stderr, and exits FM_HOST_UNAVAILABLE_EXIT (69). That
# status is reserved for this one meaning. It is deliberately not 75, which a
# remote read uses for "the wait closed with nothing new, the channel is caught
# up", nor 76, "preempted": a closed host has proven neither.
#
# A command already running when the host closes is cancelled. It reports 69 only
# when it provably never started or only reads; otherwise it reports 255, the
# transport's existing "remote completion unknown", because it may have acted.
#
# ON THE PARENT
#
# A caller that gets 69 defers: no repair, no relaunch, no alarm. The last
# answer is remembered per secondmate in state/.host-availability-<id> as
# "effective=<state> reason=<reason> observed=<epoch>", so held work is not
# retried against a host known to be closed and an asleep host can still be
# explained. Any refusal may write it and any answer that proves the host open
# clears it; the secondmate liveness probe asks on a fixed cadence, so a reopened
# host is noticed without another caller having to try.

# shellcheck disable=SC2034 # Constants and result globals are read by sourcing callers.
FM_HOST_UNAVAILABLE_EXIT=69
FM_HOST_AVAILABILITY_MAX_AGE=10
FM_HOST_CUT_OFF_PHRASE='this host stopped being available'
FM_HOST_AVAILABILITY_LINE=
FM_HOST_AVAILABILITY_EFFECTIVE=
FM_HOST_AVAILABILITY_REASON=
FM_HOST_AVAILABILITY_OBSERVED=0

fm_host_availability_link() {
  printf '%s\n' "${FM_HOST_AVAILABILITY_LINK:-/etc/firstmate/host-availability}"
}

fm_host_yield_hook() {
  printf '%s\n' "${FM_HOST_YIELD_HOOK:-/etc/firstmate/host-yield}"
}

# 0 when this host publishes an availability state. A directory that exists but
# cannot be searched hides the answer, so it counts as gated rather than absent.
fm_host_availability_gated() {
  local link parent
  link=$(fm_host_availability_link)
  [ ! -e "$link" ] && [ ! -L "$link" ] || return 0
  parent=${link%/*}
  [ -d "$parent" ] && [ ! -x "$parent" ]
}

_fm_host_availability_parse() { # <line>
  local line=$1 word key value seen=' ' version='' updated='' now age
  local effective='' reason=''
  local -a words=()
  local LC_ALL=C # keep a-z from matching capitals in the account's locale
  case "$line" in ''|*[!a-z0-9.=\ _-]*) return 1 ;; esac
  IFS=' ' read -r -a words <<< "$line"
  for word in "${words[@]}"; do
    case "$word" in *=*=*|=*|*=) return 1 ;; *=*) ;; *) return 1 ;; esac
    key=${word%%=*}
    value=${word#*=}
    case "$seen" in *" $key "*) return 1 ;; esac
    seen="$seen$key "
    case "$key" in
      v) version=$value ;;
      effective) effective=$value ;;
      reason) reason=$value ;;
      updated) updated=$value ;;
    esac
  done
  [ "$version" = 1 ] && [ -n "$reason" ] || return 1
  case "$effective" in open|frozen|closed) ;; *) return 1 ;; esac
  case "$updated" in ''|*[!0-9]*|0*) return 1 ;; esac
  [ "${#updated}" -le 12 ] || return 1
  now=$(date +%s) || return 1
  age=$((now - updated))
  [ "$age" -le "$FM_HOST_AVAILABILITY_MAX_AGE" ] &&
    [ "$age" -ge "-$FM_HOST_AVAILABILITY_MAX_AGE" ] || return 1
  FM_HOST_AVAILABILITY_LINE=$line
  FM_HOST_AVAILABILITY_EFFECTIVE=$effective
  FM_HOST_AVAILABILITY_REASON=$reason
}

# Read this host's state now. Always succeeds and always sets the three result
# globals, so a caller can never mistake a failed read for an open host.
fm_host_availability_read() {
  local link content=''
  if ! fm_host_availability_gated; then
    FM_HOST_AVAILABILITY_LINE='effective=open reason=not-gated'
    FM_HOST_AVAILABILITY_EFFECTIVE=open
    FM_HOST_AVAILABILITY_REASON=not-gated
    return 0
  fi
  link=$(fm_host_availability_link)
  # A successful bounded read means the limit or a NUL was hit, so a genuine
  # state line always ends the read at end of file.
  if [ -f "$link" ] && [ -r "$link" ] &&
    ! IFS= read -r -d '' -n 4097 content < "$link" 2>/dev/null &&
    _fm_host_availability_parse "${content%$'\n'}"; then
    return 0
  fi
  FM_HOST_AVAILABILITY_LINE='effective=closed reason=unknown'
  FM_HOST_AVAILABILITY_EFFECTIVE=closed
  FM_HOST_AVAILABILITY_REASON=unknown
}

fm_host_availability_open() {
  fm_host_availability_read
  [ "$FM_HOST_AVAILABILITY_EFFECTIVE" = open ]
}

fm_host_availability_refusal() {
  printf 'host-unavailable: effective=%s reason=%s\n' \
    "$FM_HOST_AVAILABILITY_EFFECTIVE" "$FM_HOST_AVAILABILITY_REASON"
}

# --- parent side --------------------------------------------------------------

# Pull the effective state and reason out of a refused command's output.
fm_host_unavailable_parse() { # <output>
  local fields
  fields=$(printf '%s\n' "$1" | sed -n \
    's/^host-unavailable: effective=\([a-z]\{1,\}\) reason=\([a-z0-9._-]\{1,\}\)$/\1 \2/p' | tail -1)
  FM_HOST_AVAILABILITY_EFFECTIVE=${fields%% *}
  FM_HOST_AVAILABILITY_REASON=${fields#* }
  case "$FM_HOST_AVAILABILITY_EFFECTIVE" in
    frozen|closed) ;;
    *) FM_HOST_AVAILABILITY_EFFECTIVE=closed FM_HOST_AVAILABILITY_REASON=unknown ;;
  esac
}

# The one plain-language wording for each reason, from the last parse or load.
fm_host_unavailable_phrase() {
  case "$FM_HOST_AVAILABILITY_REASON" in
    game) printf 'the owner is gaming' ;;
    gpu) printf 'the owner is using the graphics card' ;;
    memory) printf 'the PC is short of memory for its owner' ;;
    thaw-wait) printf 'the owner just stopped gaming, reopening shortly' ;;
    presence-stale) printf 'the PC cannot tell whether its owner is using it' ;;
    mode-mine) printf 'the owner has the PC' ;;
    mode-work) printf 'the owner has the PC for work' ;;
    *) printf 'the PC is not confirming that it is lent' ;;
  esac
}

fm_host_availability_note_path() { # <state-dir> <id>
  case "$2" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s/.host-availability-%s\n' "$1" "$2"
}

# Remember a refusal. Parses <output> first, so the phrase is ready afterwards.
fm_host_availability_note() { # <state-dir> <id> <output>
  local path tmp
  fm_host_unavailable_parse "$3"
  path=$(fm_host_availability_note_path "$1" "$2") || return 1
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$path.XXXXXX" 2>/dev/null) || return 1
  if printf 'effective=%s reason=%s observed=%s\n' "$FM_HOST_AVAILABILITY_EFFECTIVE" \
    "$FM_HOST_AVAILABILITY_REASON" "$(date +%s)" > "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# 0 when the last answer from this secondmate's host was a refusal. Loads its
# state, reason, and observation time.
fm_host_availability_noted_closed() { # <state-dir> <id>
  local path line=''
  path=$(fm_host_availability_note_path "$1" "$2") || return 1
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  IFS= read -r line < "$path" 2>/dev/null || true
  fm_host_unavailable_parse "host-unavailable: ${line% observed=*}"
  FM_HOST_AVAILABILITY_OBSERVED=${line##* observed=}
  case "$FM_HOST_AVAILABILITY_OBSERVED" in ''|*[!0-9]*) FM_HOST_AVAILABILITY_OBSERVED=0 ;; esac
}

# Ask the host now, through the one command that answers in every state. Returns
# 0 and remembers the refusal when the host is not open. A host that cannot be
# reached counts as still closed only when its last answer was a refusal, since
# a PC its owner took back may simply be asleep.
fm_host_availability_ask_closed() { # <bin-dir> <state-dir> <id>
  local out rc=0 effective reason
  out=$("$1/fm-on.sh" "$3" fm-host-availability.sh status < /dev/null 2>/dev/null) || rc=$?
  if [ "$rc" -eq 255 ]; then
    fm_host_availability_noted_closed "$2" "$3"
    return
  fi
  [ "$rc" -eq 0 ] || return 1
  effective=$(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^effective=//p')
  reason=$(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^reason=//p')
  case "$effective" in
    frozen|closed) ;;
    open) fm_host_availability_note_clear "$2" "$3" || true; return 1 ;;
    *) return 1 ;;
  esac
  fm_host_availability_note "$2" "$3" "host-unavailable: effective=$effective reason=$reason" || true
}

fm_host_availability_note_clear() { # <state-dir> <id>
  local path
  path=$(fm_host_availability_note_path "$1" "$2") || return 1
  rm -f -- "$path"
}
