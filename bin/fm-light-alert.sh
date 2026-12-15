#!/usr/bin/env bash
# fm-light-alert.sh - the one reusable physical alert signal: pulse the room's
# lamps once, for any caller, and put them back exactly as they were.
#
# WHY THIS EXISTS: a chat message is not a signal when nobody is reading chat.
# A worker frozen on an on-screen approval dialog sat for hours with its
# escalation sitting unread, because every channel firstmate had was a channel
# the captain had to be looking at. This turns an alert into something the room
# does.
#
# This file owns ONLY the signal. It takes the reason as an argument and knows
# nothing about what produced it, so a second condition reuses it by calling it
# with a different reason rather than by growing a branch here. The conditions
# that call it today (a worker stuck behind an on-screen dialog, and a fleet
# with no useful work under way) live in bin/fm-light-alert-tick.sh, and
# config/light-alert-conditions names the events they pass.
# docs/light-alert.md is the operator reference and
# docs/configuration.md "Light alert signal" is its index entry.
#
# USAGE
#   fm-light-alert.sh pulse <reason>   one alert pulse; <reason> is logged and
#                                      is the only thing a caller must supply
#   fm-light-alert.sh status           resolved settings and reachability; the
#                                      token is never printed, only its source
#
# BEHAVIOUR of one pulse, in order:
#   1. Read every configured lamp, recording its appearance AND the reading's
#      own last_reported stamp.
#   2. Snapshot with Home Assistant's own scene.create. The scene, not this
#      script's reading, is what restores: hand-rolled restore would have to
#      re-derive every attribute Home Assistant already knows how to put back.
#   3. Alternate the lamps between the alert colour and their own captured
#      appearance for the configured duration, ending on the captured side.
#   4. Let the pulse's command burst drain, restore the scene, then poll until
#      each lamp reports an appearance that matches what step 1 recorded, carries
#      a newer last_reported stamp than step 1 saw, and HOLDS that for stable_secs.
#   5. A restore that cannot be confirmed is retried, with the direct per-lamp
#      calls added from the second attempt. Only after every attempt fails does
#      this report loudly, because the one unacceptable outcome of an alert
#      about something being stuck is leaving the captain's room stuck red.
#
# WHY STEP 4 IS SHAPED THAT WAY, and the defect it is the fix for: these are
# Tuya lamps, and on this task's first real run Home Assistant was serving a
# reading five hours old while the lamps obeyed every command. Comparing a
# read-back against the capture then compares a frozen reading with itself: it
# matches, the restore is declared verified, and nothing is actually known.
# A lamp whose last_reported has not moved has told Home Assistant nothing since
# before the pulse, and that is an unconfirmed restore however good its value
# looks. Asking Home Assistant to refresh (homeassistant.update_entity) does NOT
# fix this - measured, it changes nothing on this integration. The entity's own
# report stamp is the only freshness evidence available, so the confirmation is
# built on it; see report_stamp below for why it is last_reported rather than
# last_updated.
#
# FAILURE POSTURE, which is the whole reason this is safe to call from
# supervision: an alarm that breaks the thing it is alarming about is worse than
# no alarm. Unreachable lamps, a missing token, a missing tool, and a disabled
# or absent configuration are QUIET - one log line, exit 1, nothing propagated.
# Every network call is bounded and the whole pulse is bounded, so a hung Home
# Assistant cannot hold a caller. The single LOUD outcome is an unconfirmed
# restore: it logs at error level, queues a check wake so firstmate escalates it
# to the captain, and exits 2. Callers are expected to ignore the exit status;
# it exists for tests and for a human running this by hand.
#
# CONFIGURATION: config/light-alert, local and gitignored, because the lamps,
# the Home Assistant address, and the token's location are this machine's
# facts and belong in no shared file. An absent file means disabled, so a clone
# of this repo never reaches for a stranger's lights.
# The token is READ from where it already lives (podlehome's config.toml) and is
# never copied into this repository, a config file, a log line, or a wake.
# Keys, all optional except the two with no sane default:
#   enabled=1               0 or absent disables every pulse
#   base_url=               Home Assistant base URL (no default: site fact)
#   entities=a,b            comma-separated light entity ids (no default)
#   token_file=             TOML file holding `token = "..."` under
#                           [home_assistant]; defaults are tried in the order in
#                           resolve_token_file below
#   duration_secs=5         how long one pulse lasts
#   pulse_interval_secs=0.4 one half-cycle, so the alternation reads as a pulse
#                           rather than a colour change
#   alert_rgb=255,0,0       the alert colour
#   max_commands=12         hard cap on the light calls one pulse may issue; see
#                           run_pulse for why this matters more than the interval
#   restore_attempts=3      restore tries before the loud report
#   quiesce_secs=3          pause between the last pulse call and the restore,
#                           so the burst has drained before the restore is sent
#   settle_secs=1           wait after a restore before the first read-back
#   stable_secs=5           how long the restored appearance must HOLD before it
#                           counts as confirmed; see verify_restore
#   verify_window_secs=20   how long one attempt waits for that; both the device
#                           and the integration lag a command, so a single read
#                           proves nothing
#   verify_poll_secs=1      read-back interval inside that window
#   request_timeout_secs=10 per Home Assistant call
#   max_secs=120            whole-pulse bound, including every restore attempt
#                           and its verification window
# Every key has an FM_LIGHT_ALERT_<KEY> environment override, which is how the
# tests drive it and how an operator tries a setting without editing the file.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE resolve the
# home exactly as the other bin/ scripts do.
#   FM_LIGHT_ALERT_HTTP   test seam: when set, it REPLACES the real Home
#                         Assistant call and is run as
#                         `<cmd> <method> <path> <body>`, printing the response
#                         body and returning non-zero for a failed request.
#                         Production leaves it unset. Nothing else in this file
#                         knows whether Home Assistant is real.
#   FM_LIGHT_ALERT_LOG    override the log path (default state/light-alert.log).
#
# Requires: curl and jq. A missing one is a quiet failure, never a crash.
#
# Exit status: 0 pulsed and restore confirmed, 1 quiet failure (disabled,
# misconfigured, unreachable, tool missing), 2 LOUD failure (the pulse ran and
# the restore could not be confirmed), 3 usage error.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG_FILE="$CONFIG/light-alert"
LOG="${FM_LIGHT_ALERT_LOG:-$STATE/light-alert.log}"
LOCK="$STATE/.light-alert.lock"
# One fixed scene id, reused by every pulse. scene.create replaces a scene of
# the same id, so repeated alerts leave one transient entity behind rather than
# one per alert, and a scene stranded by a killed pulse is overwritten by the
# next snapshot instead of restoring a stale appearance.
SCENE_ID=fm_light_alert_restore
LOG_MAX_BYTES=${FM_LIGHT_ALERT_LOG_MAX_BYTES:-262144}

# Defaults for everything that has one. base_url and entities deliberately do
# not: guessing another machine's Home Assistant or another room's lamps is a
# worse outcome than being disabled.
CFG_ENABLED=0
CFG_BASE_URL=
CFG_ENTITIES=
CFG_TOKEN_FILE=
CFG_DURATION_SECS=5
CFG_PULSE_INTERVAL_SECS=0.4
CFG_ALERT_RGB=255,0,0
CFG_MAX_COMMANDS=12
CFG_RESTORE_ATTEMPTS=3
CFG_QUIESCE_SECS=3
CFG_SETTLE_SECS=1
CFG_STABLE_SECS=5
CFG_VERIFY_WINDOW_SECS=20
CFG_VERIFY_POLL_SECS=1
CFG_REQUEST_TIMEOUT_SECS=10
CFG_MAX_SECS=120

TOKEN=
ENTITY_LIST=()
# Parallel arrays, indexed with ENTITY_LIST, holding what step 1 read: the
# compact comparison key used to verify the restore, the reading's own
# last_updated stamp, which is what proves a later reading is a NEW one rather
# than the same frozen one, and the service payload that reproduces the lamp's
# captured appearance during the pulse.
CAPTURED_KEY=()
CAPTURED_STAMP=()
CAPTURED_RESTORE_PAYLOAD=()
# Wall-clock bound for the whole pulse, set once at the start of cmd_pulse. Every
# wait consults it, so no combination of retries and verification windows can
# outlast max_secs.
PULSE_DEADLINE=0
# Set once the snapshot scene exists. From then on an interrupted pulse owes
# the lamps a restore, because the alternation may have stopped on the alert
# colour.
SCENE_TAKEN=0

usage() {
  echo "usage: fm-light-alert.sh pulse <reason> | status" >&2
  exit 3
}

# Lock and wake primitives come from the fleet's owner rather than a second
# copy here. Loaded on demand, because sourcing it creates the state directory
# and `status` should be able to print settings without touching the home.
WAKE_LIB_LOADED=0
require_wake_lib() {
  [ "$WAKE_LIB_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  WAKE_LIB_LOADED=1
}

now_epoch() { date +%s; }

# Logging is the whole quiet-failure channel, so it must not itself be a way to
# fail: an unwritable state directory degrades to stderr rather than aborting a
# caller that only wanted a light to blink.
log() {  # <level> <message>
  local level=$1 msg=$2 line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $level fm-light-alert: $msg"
  if [ -d "$STATE" ] && [ ! -L "$STATE" ]; then
    rotate_log
    printf '%s\n' "$line" >> "$LOG" 2>/dev/null || printf '%s\n' "$line" >&2
  else
    printf '%s\n' "$line" >&2
  fi
}

# A log nothing reads must still not grow without bound; one generation back is
# enough to see what the last alert did.
rotate_log() {
  local size
  size=$(wc -c < "$LOG" 2>/dev/null) || return 0
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$size" -ge "$LOG_MAX_BYTES" ] || return 0
  mv -f "$LOG" "$LOG.1" 2>/dev/null || true
}

# The loud channel. The log line is the record; the wake is what actually
# reaches the captain, because firstmate reads its queue and the log only on
# demand. Queueing it is best-effort for the same reason everything else here
# is: a home with no wake queue must not turn a lamp problem into a crash.
report_loudly() {  # <message>
  local msg=$1
  log error "$msg"
  require_wake_lib 2>/dev/null || return 0
  fm_wake_append check light-alert "check: light-alert: $msg" 2>/dev/null || true
}

# --- configuration ----------------------------------------------------------

# Read config/light-alert, then let FM_LIGHT_ALERT_<KEY> override each value.
# Unknown keys are ignored rather than rejected so a newer example config does
# not break an older checkout mid-fleet-update.
load_config() {
  local line key value env_name env_value
  if [ -f "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      case "$line" in *=*) ;; *) continue ;; esac
      key=${line%%=*}
      value=${line#*=}
      key=${key//[[:space:]]/}
      value=${value#"${value%%[![:space:]]*}"}
      value=${value%"${value##*[![:space:]]}"}
      assign_config "$key" "$value"
    done < "$CONFIG_FILE"
  fi
  for key in enabled base_url entities token_file duration_secs \
    pulse_interval_secs alert_rgb max_commands restore_attempts \
    quiesce_secs settle_secs \
    stable_secs verify_window_secs verify_poll_secs request_timeout_secs \
    max_secs; do
    env_name="FM_LIGHT_ALERT_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
    env_value=${!env_name:-}
    [ -n "$env_value" ] || continue
    assign_config "$key" "$env_value"
  done
}

assign_config() {  # <key> <value>
  case "$1" in
    enabled) case "$2" in 1|on|true|yes) CFG_ENABLED=1 ;; *) CFG_ENABLED=0 ;; esac ;;
    base_url) CFG_BASE_URL=${2%/} ;;
    entities) CFG_ENTITIES=$2 ;;
    token_file) CFG_TOKEN_FILE=$2 ;;
    duration_secs) CFG_DURATION_SECS=$2 ;;
    pulse_interval_secs) CFG_PULSE_INTERVAL_SECS=$2 ;;
    alert_rgb) CFG_ALERT_RGB=$2 ;;
    max_commands) CFG_MAX_COMMANDS=$2 ;;
    restore_attempts) CFG_RESTORE_ATTEMPTS=$2 ;;
    quiesce_secs) CFG_QUIESCE_SECS=$2 ;;
    settle_secs) CFG_SETTLE_SECS=$2 ;;
    stable_secs) CFG_STABLE_SECS=$2 ;;
    verify_window_secs) CFG_VERIFY_WINDOW_SECS=$2 ;;
    verify_poll_secs) CFG_VERIFY_POLL_SECS=$2 ;;
    request_timeout_secs) CFG_REQUEST_TIMEOUT_SECS=$2 ;;
    max_secs) CFG_MAX_SECS=$2 ;;
    *) ;;
  esac
}

positive_number() {  # <value>
  case "$1" in
    ''|*[!0-9.]*|*.*.*) return 1 ;;
  esac
  awk -v v="$1" 'BEGIN { exit !(v + 0 > 0) }'
}

positive_int() {  # <value>
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -gt 0 ]
}

# Exactly three comma-separated 0-255 integers. The value reaches jq as raw
# JSON, so a loose check here would be a way to put arbitrary JSON into a
# service call.
byte_channel_triple() {  # <value>
  local value=$1 field count=0
  while [ -n "$value" ]; do
    field=${value%%,*}
    case "$value" in *,*) value=${value#*,} ;; *) value= ;; esac
    case "$field" in ''|*[!0-9]*) return 1 ;; esac
    [ "$field" -le 255 ] || return 1
    count=$((count + 1))
  done
  [ "$count" -eq 3 ]
}

# Validate everything before the first call, so a typo in the config is one
# quiet log line rather than a half-finished pulse with the lamps left red.
validate_config() {
  local e
  [ -n "$CFG_BASE_URL" ] || { log info "no base_url configured; nothing to alert on"; return 1; }
  case "$CFG_BASE_URL" in http://*|https://*) ;; *) log warn "base_url is not an http(s) URL"; return 1 ;; esac
  [ -n "$CFG_ENTITIES" ] || { log info "no entities configured; nothing to alert on"; return 1; }
  ENTITY_LIST=()
  local rest=$CFG_ENTITIES
  while [ -n "$rest" ]; do
    e=${rest%%,*}
    case "$rest" in *,*) rest=${rest#*,} ;; *) rest= ;; esac
    e=${e//[[:space:]]/}
    [ -n "$e" ] || continue
    case "$e" in
      light.*) ;;
      *) log warn "entity '$e' is not a light entity; refusing to drive it"; return 1 ;;
    esac
    case "$e" in *[!a-z0-9._]*) log warn "entity '$e' is not a valid entity id"; return 1 ;; esac
    ENTITY_LIST+=("$e")
  done
  [ "${#ENTITY_LIST[@]}" -gt 0 ] || { log warn "entities resolved to an empty list"; return 1; }
  byte_channel_triple "$CFG_ALERT_RGB" || { log warn "alert_rgb must be three 0-255 numbers, r,g,b"; return 1; }
  positive_number "$CFG_DURATION_SECS" || { log warn "duration_secs must be a positive number"; return 1; }
  positive_number "$CFG_PULSE_INTERVAL_SECS" || { log warn "pulse_interval_secs must be a positive number"; return 1; }
  positive_number "$CFG_QUIESCE_SECS" || { log warn "quiesce_secs must be a positive number"; return 1; }
  positive_number "$CFG_SETTLE_SECS" || { log warn "settle_secs must be a positive number"; return 1; }
  positive_int "$CFG_STABLE_SECS" || { log warn "stable_secs must be a positive integer"; return 1; }
  positive_int "$CFG_MAX_COMMANDS" || { log warn "max_commands must be a positive integer"; return 1; }
  [ "$CFG_MAX_COMMANDS" -ge 2 ] || { log warn "max_commands must allow at least one alert-and-back cycle"; return 1; }
  positive_int "$CFG_RESTORE_ATTEMPTS" || { log warn "restore_attempts must be a positive integer"; return 1; }
  positive_int "$CFG_VERIFY_WINDOW_SECS" || { log warn "verify_window_secs must be a positive integer"; return 1; }
  positive_number "$CFG_VERIFY_POLL_SECS" || { log warn "verify_poll_secs must be a positive number"; return 1; }
  positive_int "$CFG_REQUEST_TIMEOUT_SECS" || { log warn "request_timeout_secs must be a positive integer"; return 1; }
  positive_int "$CFG_MAX_SECS" || { log warn "max_secs must be a positive integer"; return 1; }
  return 0
}

# The token already exists on this machine for podlehome; this reads it from
# there every run rather than taking a copy, so revoking it in one place
# revokes it everywhere and no second copy can be committed by accident.
resolve_token_file() {
  local candidate
  for candidate in \
    "$CFG_TOKEN_FILE" \
    "${APPDATA:-}/podlehome/config.toml" \
    "$HOME/.config/podlehome/config.toml"; do
    [ -n "$candidate" ] || continue
    [ -f "$candidate" ] && [ -r "$candidate" ] || continue
    printf '%s' "$candidate"
    return 0
  done
  return 1
}

# Read `token = "..."` from the [home_assistant] table only, so a token for some
# other service further down the file is never sent to Home Assistant.
load_token() {
  local file
  file=$(resolve_token_file) || {
    log info "no readable Home Assistant token file; set token_file in $CONFIG_FILE"
    return 1
  }
  TOKEN=$(awk '
    /^[[:space:]]*\[/ { in_ha = ($0 ~ /^[[:space:]]*\[home_assistant\][[:space:]]*$/); next }
    in_ha && /^[[:space:]]*token[[:space:]]*=/ {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      sub(/^"/, "", line)
      sub(/"[[:space:]]*$/, "", line)
      print line
      exit
    }
  ' "$file" 2>/dev/null) || TOKEN=
  if [ -z "$TOKEN" ]; then
    log info "token file $file has no [home_assistant] token"
    return 1
  fi
  return 0
}

# --- Home Assistant calls ---------------------------------------------------

# The single place a request is made. Every caller goes through it, so the test
# seam, the timeout, and the Authorization header exist exactly once.
ha_request() {  # <method> <path> [body] -> response body on stdout
  local method=$1 path=$2 body=${3:-} out status
  local args=()
  if [ -n "${FM_LIGHT_ALERT_HTTP:-}" ]; then
    "$FM_LIGHT_ALERT_HTTP" "$method" "$path" "$body"
    return $?
  fi
  args=(-sS --max-time "$CFG_REQUEST_TIMEOUT_SECS" -w '\n%{http_code}' -X "$method"
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json')
  [ -z "$body" ] || args+=(--data "$body")
  out=$(curl "${args[@]}" "$CFG_BASE_URL$path" 2>/dev/null) || return 1
  status=${out##*$'\n'}
  out=${out%$'\n'*}
  case "$status" in 2??) ;; *) return 1 ;; esac
  printf '%s' "$out"
}

json_entity_array() {  # <entity>... -> ["a","b"]
  local sep='' out='[' e
  for e in "$@"; do
    out="$out$sep\"$e\""
    sep=,
  done
  printf '%s]' "$out"
}

# Ask Home Assistant to poll the devices now.
# MEASURED, 2026-12-14, against the captain's own lamps: on this Tuya cloud
# integration this call succeeds and changes nothing - the lamps had been
# reporting a reading five hours old while still obeying every command, and this
# did not unfreeze them. It is kept because it is correct and useful for a
# polling integration, and because it costs one call. It is NOT what makes the
# verification below trustworthy; nothing a caller can ask for is. Only the
# entity's own last_updated moving proves the reading is a new one.
refresh_entities() {
  local payload
  payload="{\"entity_id\":$(json_entity_array "${ENTITY_LIST[@]}")}"
  if ! ha_request POST /api/services/homeassistant/update_entity "$payload" >/dev/null; then
    log warn "could not force a fresh device read; the reading may be stale"
    return 1
  fi
  return 0
}

# Capture what each lamp looks like right now, as three derived values from ONE
# read so they cannot disagree: a comparison key, the freshness anchor that
# makes the comparison mean something, and the service payload that reproduces
# the lamp's appearance during the pulse.
capture_states() {
  local i e response key payload stamp
  CAPTURED_KEY=()
  CAPTURED_STAMP=()
  CAPTURED_RESTORE_PAYLOAD=()
  for i in "${!ENTITY_LIST[@]}"; do
    e=${ENTITY_LIST[$i]}
    response=$(ha_request GET "/api/states/$e") || {
      log warn "could not read $e; skipping this alert"
      return 1
    }
    key=$(printf '%s' "$response" | state_key) || return 1
    [ -n "$key" ] || { log warn "could not classify the state of $e"; return 1; }
    stamp=$(printf '%s' "$response" | report_stamp) || stamp=
    payload=$(printf '%s' "$response" | restore_payload "$e") || return 1
    CAPTURED_KEY[i]=$key
    CAPTURED_STAMP[i]=$stamp
    CAPTURED_RESTORE_PAYLOAD[i]=$payload
  done
  return 0
}

# The comparison key is deliberately narrow: on/off, brightness, colour mode,
# and the one colour value that mode actually uses. Hue and saturation are
# rounded because Home Assistant reports them as floats that a device round-trip
# perturbs in the last decimal; a restore is not wrong because a lamp came back
# at 307.0 instead of 307.00001, and treating it as wrong would make the loud
# channel fire on every pulse and so mean nothing.
state_key() {
  jq -r '
    [ .state,
      ((.attributes.brightness // "none") | tostring),
      (.attributes.color_mode // "none"),
      (if .attributes.hs_color then
         ((.attributes.hs_color[0] | round | tostring) + "/" + (.attributes.hs_color[1] | round | tostring))
       else "none" end),
      ((.attributes.color_temp_kelvin // "none") | tostring)
    ] | join("|")
  ' 2>/dev/null
}

# The freshness anchor: when the integration last HEARD from this device, not
# when its value last changed.
# MEASURED on the captain's lamps: last_reported does not advance on its own -
# this Tuya integration is push-only and reports nothing on a timer - so a
# stamp that moved means a real report arrived, and a stamp that did not means
# the integration has heard nothing from the device. That is exactly the
# question verification has to answer.
# last_reported is preferred over last_updated because Home Assistant leaves
# last_updated alone when a report carries the value the entity already had,
# and a lamp restored to the appearance it started with is precisely that case:
# anchoring on last_updated would call a correct restore unconfirmed whenever
# the pulse's intermediate colours went unreported. last_updated is the
# fallback for a Home Assistant too old to carry last_reported.
report_stamp() {  # state JSON on stdin
  jq -r '.last_reported // .last_updated // ""' 2>/dev/null
}

# The payload that puts ONE lamp back the way it was, used for the captured half
# of each pulse cycle. The scene is what performs the real restore; this exists
# because asking Home Assistant to apply a whole scene several times a second is
# a heavier call than setting one light, and the pulse has to be quick.
# A lamp that was off is reproduced as off, so an alert never silently leaves a
# lamp the captain had turned off burning at some invented colour.
restore_payload() {  # <entity> ; state JSON on stdin
  local entity=$1
  jq -c --arg entity "$entity" '
    if .state != "on" then
      { service: "turn_off", data: { entity_id: $entity } }
    else
      { service: "turn_on",
        data: ( { entity_id: $entity }
          + (if .attributes.brightness then { brightness: .attributes.brightness } else {} end)
          + (if .attributes.color_mode == "color_temp" and .attributes.color_temp_kelvin then
               { color_temp_kelvin: .attributes.color_temp_kelvin }
             elif .attributes.hs_color then
               { hs_color: .attributes.hs_color }
             else {} end) ) }
    end
  ' 2>/dev/null
}

snapshot_scene() {
  local payload
  payload="{\"scene_id\":\"$SCENE_ID\",\"snapshot_entities\":$(json_entity_array "${ENTITY_LIST[@]}")}"
  if ! ha_request POST /api/services/scene/create "$payload" >/dev/null; then
    log warn "could not snapshot the lamps; refusing to pulse without a way back"
    return 1
  fi
  return 0
}

# Put every lamp back to its captured appearance in as FEW calls as possible:
# lamps whose captured appearance is identical, which is the ordinary case for a
# pair of lamps in one room, share one call. Call count is the scarce resource
# here - see run_pulse - so this groups rather than looping per lamp.
apply_captured() {
  local i g found signature service data entities rc=0
  local group_signature=() group_entities=() group_service=() group_data=()
  for i in "${!ENTITY_LIST[@]}"; do
    service=$(printf '%s' "${CAPTURED_RESTORE_PAYLOAD[$i]}" | jq -r '.service' 2>/dev/null) || { rc=1; continue; }
    # The signature deliberately drops entity_id: what makes two lamps groupable
    # is that everything ELSE about the call is the same.
    data=$(printf '%s' "${CAPTURED_RESTORE_PAYLOAD[$i]}" | jq -cS 'del(.data.entity_id) | .data' 2>/dev/null) || { rc=1; continue; }
    signature="$service $data"
    found=0
    for ((g = 0; g < ${#group_signature[@]}; g++)); do
      [ "${group_signature[$g]}" = "$signature" ] && { found=1; break; }
    done
    if [ "$found" = 0 ]; then
      group_signature[g]=$signature
      group_entities[g]=
      group_service[g]=$service
      group_data[g]=$data
    fi
    group_entities[g]="${group_entities[$g]} ${ENTITY_LIST[$i]}"
  done
  for ((g = 0; g < ${#group_signature[@]}; g++)); do
    # shellcheck disable=SC2086  # entity ids are validated and carry no spaces
    entities=$(json_entity_array ${group_entities[$g]})
    data=$(printf '%s' "${group_data[$g]}" | jq -c --argjson entity "$entities" \
      '. + { entity_id: $entity }' 2>/dev/null) || { rc=1; continue; }
    ha_request POST "/api/services/light/${group_service[$g]}" "$data" >/dev/null || rc=1
  done
  return "$rc"
}

# One call that puts EVERY lamp into the alert colour, not one call per lamp.
# Measured on the captain's lamps: a call that actually changes a Tuya light
# costs about a quarter of a second, so per-lamp calls both double the time a
# half-cycle takes and visibly stagger the lamps. One call keeps them together
# and halves the traffic a cloud integration has to absorb during the burst.
# Each lamp keeps its own brightness so the pulse reads as a colour alternation
# rather than a brightness jump; a lamp that was off has none to keep, so it
# pulses at full, which is the point for a lamp that was dark.
apply_alert_colour() {
  local i g found brightness grouped data rc=0
  local group_brightness=() group_entities=()
  # Group by brightness, so lamps that share one usually take a single call.
  for i in "${!ENTITY_LIST[@]}"; do
    brightness=$(printf '%s' "${CAPTURED_RESTORE_PAYLOAD[$i]}" | jq -r '.data.brightness // empty' 2>/dev/null)
    case "$brightness" in ''|*[!0-9]*) brightness=255 ;; esac
    found=0
    for ((g = 0; g < ${#group_brightness[@]}; g++)); do
      [ "${group_brightness[$g]}" = "$brightness" ] && { found=1; break; }
    done
    if [ "$found" = 0 ]; then
      group_brightness[g]=$brightness
      group_entities[g]=
    fi
    group_entities[g]="${group_entities[g]} ${ENTITY_LIST[$i]}"
  done
  for ((g = 0; g < ${#group_brightness[@]}; g++)); do
    brightness=${group_brightness[$g]}
    # shellcheck disable=SC2086  # entity ids are validated and carry no spaces
    grouped=$(json_entity_array ${group_entities[$g]})
    data=$(jq -cn --argjson entity "$grouped" --argjson brightness "$brightness" \
      --argjson rgb "[${CFG_ALERT_RGB}]" \
      '{ entity_id: $entity, rgb_color: $rgb, brightness: $brightness }' 2>/dev/null) || { rc=1; continue; }
    ha_request POST /api/services/light/turn_on "$data" >/dev/null || rc=1
  done
  return "$rc"
}

# The pulse itself. It always ends on the captured side, so even a pulse killed
# between here and the scene restore leaves the lamps closer to right than to
# red. A call that fails mid-pulse is logged once and the loop continues to its
# end rather than abandoning the lamps at whatever half-cycle failed.
# The deadline is checked after the captured half, so the pulse never stops on
# the alert colour and never overruns by more than one half-cycle.
#
# COMMAND COUNT IS THE SCARCE RESOURCE, and this is the lesson of the ten-cycle
# run that produced the defect this whole file was re-examined for. These lamps
# are driven through the Tuya cloud, and a fast alternation is a burst of
# commands at a device that answers each one over the internet. Pushed hard
# enough, two things happen, both observed: a command from the burst overtakes
# the restore and the lamp stays on the alert colour, and the integration stops
# reporting the device's state at all, after which nothing about it can be
# confirmed. Neither is fixed by retrying harder - a saturated device ignores
# the retries too.
# So the pulse is budgeted rather than merely timed: max_commands caps the calls
# one pulse may issue whatever the interval says, grouping keeps each half-cycle
# to as few calls as the lamps allow, and the default interval is set where the
# alternation still reads as an alarm without hammering. Lowering the interval
# or raising the cap trades the captain's lamps for a slightly snappier flash.
run_pulse() {  # <deadline-epoch>
  local deadline=$1 failures=0 budget=$CFG_MAX_COMMANDS
  while :; do
    apply_alert_colour || failures=$((failures + 1))
    budget=$((budget - 1))
    sleep "$CFG_PULSE_INTERVAL_SECS"
    apply_captured || failures=$((failures + 1))
    budget=$((budget - 1))
    [ "$(now_epoch)" -lt "$deadline" ] || break
    if [ "$budget" -lt 2 ]; then
      log info "pulse stopped at its command budget of $CFG_MAX_COMMANDS"
      break
    fi
    sleep "$CFG_PULSE_INTERVAL_SECS"
  done
  [ "$failures" -eq 0 ] || log warn "$failures light call(s) failed during the pulse"
  return 0
}

restore_scene() {
  ha_request POST /api/services/scene/turn_on "{\"entity_id\":\"scene.$SCENE_ID\"}" >/dev/null
}

# A pulse that is told to stop (its supervisor exiting, a timeout, a human's
# Ctrl-C) must not stop on the alert colour: the one outcome this signal may
# never have is the room left red. Once the snapshot exists, an interrupt
# therefore sends one best-effort restore, direct as well as the scene, before
# exiting. It cannot verify anything - the budget for that belongs to a normal
# pulse - so it logs that the restore was sent and unverified.
# shellcheck disable=SC2329  # invoked only through the trap strings in cmd_pulse
on_interrupt() {  # <signal>
  trap '' TERM INT HUP
  if [ "$SCENE_TAKEN" = 1 ]; then
    restore_scene || true
    apply_captured || true
    log warn "interrupted by $1; restore sent but not verified"
  fi
  exit 143
}

# Apply the captured payloads directly. This is the SECOND restore strategy, not
# a replacement for the scene: a Tuya lamp that ignored a scene call sometimes
# takes a direct one, and the alternative to trying is leaving the room red.
restore_direct() {
  apply_captured
}

# Did the restore actually land?
#
# THE TRAP THIS EXISTS TO AVOID, found on this task's first real run: comparing
# the read-back against the captured key is NOT enough. These lamps froze their
# reported state for five hours while still obeying every command, so the
# read-back can be the SAME reading the capture came from. It matches, and the
# match means nothing - the restore is reported as verified without a single
# fresh byte from the device. That is how a lamp gets left red with nothing
# said.
#
# The fix is that a confirmation needs a FRESH reading, and the entity itself
# supplies the only available proof of freshness: the pulse definitely changed
# every lamp, so if the integration is reporting at all, last_updated has moved
# past what the capture recorded. A reading still carrying the captured stamp
# is the frozen one, whatever its value, and is never a confirmation.
# A frozen entity therefore ends in `unconfirmed`, which is honest: the lamp may
# well be fine, but nothing here knows that, and the brief's rule is that a
# restore which cannot be confirmed is reported.
#
# Both the devices and the integration lag a command, so this polls for a
# window rather than reading once; the first run's single one-second read was
# far inside that lag.
#
# THE SECOND TRAP, found by running ten pulses back to back: the first matching
# reading is not the end of the story either. On cycle 10 the restore landed,
# was read back correct, and a lamp then went red seconds later - a command from
# the pulse's own burst arriving at the device AFTER the restore, because these
# lamps are driven through a cloud that queues and reorders. Passing on the
# first good reading declared success and walked away from a red lamp.
# So a confirmation requires the restored appearance to HOLD for stable_secs,
# and any disagreement inside that window restarts the hold. The pulse also
# quiesces for quiesce_secs before the restore is sent, so the burst has drained
# first; the hold is what catches whatever still slips past.
#
# Prints a diagnostic naming the first lamp that disagrees and why, because
# "a lamp is wrong" is not something the captain can act on.
verify_restore() {  # -> 0 confirmed; prints a diagnostic when not
  local deadline now i e response key stamp pending diagnostic matched_since=0
  refresh_entities || true
  now=$(now_epoch)
  deadline=$(( now + CFG_VERIFY_WINDOW_SECS ))
  # Never poll past the whole pulse's bound; a caller that asked for a light to
  # blink must not be held by a Home Assistant that stopped answering.
  [ "$deadline" -le "$PULSE_DEADLINE" ] || deadline=$PULSE_DEADLINE
  while :; do
    pending=0
    diagnostic=
    for i in "${!ENTITY_LIST[@]}"; do
      e=${ENTITY_LIST[$i]}
      if ! response=$(ha_request GET "/api/states/$e"); then
        pending=1
        diagnostic="$e could not be read back"
        continue
      fi
      key=$(printf '%s' "$response" | state_key) || key=
      stamp=$(printf '%s' "$response" | report_stamp) || stamp=
      if [ -n "${CAPTURED_STAMP[$i]}" ] && [ "$stamp" = "${CAPTURED_STAMP[$i]}" ]; then
        pending=1
        diagnostic="$e has not reported anything new since before the pulse (still $stamp), so its restore cannot be confirmed"
        continue
      fi
      if [ "$key" != "${CAPTURED_KEY[$i]}" ]; then
        pending=1
        diagnostic="$e is $key but was ${CAPTURED_KEY[$i]}"
        continue
      fi
    done
    now=$(now_epoch)
    if [ "$pending" -eq 0 ]; then
      [ "$matched_since" -ne 0 ] || matched_since=$now
      [ $(( now - matched_since )) -lt "$CFG_STABLE_SECS" ] || return 0
    else
      # Any disagreement restarts the hold: a lamp that was right and then went
      # wrong is the case this window exists to catch.
      matched_since=0
    fi
    [ "$now" -lt "$deadline" ] || break
    sleep "$CFG_VERIFY_POLL_SECS"
  done
  [ -n "$diagnostic" ] || diagnostic="the lamps matched but not for the full $CFG_STABLE_SECS s hold"
  printf '%s' "$diagnostic"
  return 1
}

# --- commands ---------------------------------------------------------------

cmd_pulse() {  # <reason>
  local reason=$1 tool deadline attempt diagnostic
  load_config
  if [ "$CFG_ENABLED" != 1 ]; then
    log info "disabled; not alerting for: $reason"
    return 1
  fi
  for tool in curl jq; do
    command -v "$tool" >/dev/null 2>&1 || {
      log info "$tool is not installed; cannot alert for: $reason"
      return 1
    }
  done
  validate_config || return 1
  load_token || return 1

  # One pulse at a time. Two overlapping pulses would snapshot each other's
  # alert colour, and the second restore would then make red the lamps' new
  # idea of normal. A pulse already running has already alerted, so declining
  # is the correct outcome rather than something to wait for.
  require_wake_lib || { log warn "could not load the lock helpers; not alerting for: $reason"; return 1; }
  if ! fm_lock_try_acquire "$LOCK" 2>/dev/null; then
    log info "another pulse is already running; not alerting for: $reason"
    return 1
  fi
  # Released on exit rather than on each return path, so an interrupt between
  # the pulse and the restore still frees the next caller to try again.
  trap 'fm_lock_release "$LOCK" 2>/dev/null || true' EXIT

  log info "alerting: $reason"
  PULSE_DEADLINE=$(( $(now_epoch) + CFG_MAX_SECS ))
  refresh_entities || true
  capture_states || return 1
  snapshot_scene || return 1
  SCENE_TAKEN=1
  trap 'on_interrupt TERM' TERM
  trap 'on_interrupt INT' INT
  trap 'on_interrupt HUP' HUP

  deadline=$(( $(now_epoch) + ${CFG_DURATION_SECS%%.*} ))
  run_pulse "$deadline"

  # Let the burst drain before sending the restore. These lamps are driven
  # through a cloud that queues commands, and a restore issued on top of a
  # still-draining queue can be overtaken by one of the pulse's own colours.
  sleep "$CFG_QUIESCE_SECS"

  attempt=1
  while [ "$attempt" -le "$CFG_RESTORE_ATTEMPTS" ]; do
    # The first attempt is the scene alone, which is the mechanism that knows
    # how to put everything back. Later attempts add the direct per-lamp calls,
    # because a device that ignored the scene has sometimes taken those.
    restore_scene || log warn "scene restore call failed (attempt $attempt)"
    [ "$attempt" -eq 1 ] || restore_direct || log warn "direct restore call failed (attempt $attempt)"
    sleep "$CFG_SETTLE_SECS"
    if diagnostic=$(verify_restore); then
      log info "restored and verified after $attempt attempt(s)"
      return 0
    fi
    log warn "restore not confirmed (attempt $attempt): $diagnostic"
    attempt=$((attempt + 1))
    if [ "$attempt" -le "$CFG_RESTORE_ATTEMPTS" ] && [ "$(now_epoch)" -ge "$PULSE_DEADLINE" ]; then
      log warn "out of time for restore attempt $attempt; max_secs is $CFG_MAX_SECS"
      break
    fi
  done

  report_loudly "the lamps may be left in the alert colour after '$reason': $diagnostic (tried $CFG_RESTORE_ATTEMPTS restores)"
  return 2
}

cmd_status() {
  local token_file reachable=no
  load_config
  printf 'enabled: %s\n' "$([ "$CFG_ENABLED" = 1 ] && echo yes || echo no)"
  printf 'config: %s\n' "$([ -f "$CONFIG_FILE" ] && echo "$CONFIG_FILE" || echo "absent ($CONFIG_FILE)")"
  printf 'base_url: %s\n' "${CFG_BASE_URL:-<unset>}"
  printf 'entities: %s\n' "${CFG_ENTITIES:-<unset>}"
  if token_file=$(resolve_token_file); then
    printf 'token_source: %s\n' "$token_file"
  else
    printf 'token_source: <none found>\n'
  fi
  printf 'duration_secs: %s\npulse_interval_secs: %s\nalert_rgb: %s\n' \
    "$CFG_DURATION_SECS" "$CFG_PULSE_INTERVAL_SECS" "$CFG_ALERT_RGB"
  printf 'log: %s\n' "$LOG"
  if validate_config >/dev/null 2>&1 && load_token >/dev/null 2>&1; then
    ha_request GET /api/ >/dev/null 2>&1 && reachable=yes
  fi
  printf 'reachable: %s\n' "$reachable"
  [ "$reachable" = yes ]
}

case "${1:-}" in
  pulse)
    [ "$#" -eq 2 ] && [ -n "$2" ] || usage
    cmd_pulse "$2"
    exit $?
    ;;
  status)
    [ "$#" -eq 1 ] || usage
    cmd_status
    exit $?
    ;;
  *) usage ;;
esac
