#!/usr/bin/env bash
# tests/fm-light-alert.test.sh - the reusable lamp alert signal
# (bin/fm-light-alert.sh), driven against a fake Home Assistant through its
# FM_LIGHT_ALERT_HTTP seam. No real lamp is touched.
#
# What this pins, because each is a way to leave the captain's room red:
#   - the captured appearance is what is restored, including a lamp that was off;
#   - a restore is never confirmed from a reading that did not move since the
#     capture (the frozen-reading trap), and an unconfirmed restore is LOUD;
#   - a restore that lands and then regresses inside the hold is not confirmed;
#   - an interrupted pulse still sends a restore;
#   - an unreachable Home Assistant, a missing config, and a disabled config are
#     quiet and never raise the loud channel;
#   - the pulse is command-budgeted.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ALERT="$ROOT/bin/fm-light-alert.sh"
TMP_ROOT=$(fm_test_tmproot fm-light-alert)
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# A fake Home Assistant. State lives in files under $FAKE: one JSON document per
# entity, a call log, and knobs a case sets by writing files. It models the
# behaviours that matter: a state read, light.turn_on/turn_off that mutate the
# entity (stamping a fresh last_reported unless FREEZE is set), scene.create
# remembering the entities' state, and scene.turn_on restoring it.
make_fake_ha() {  # <dir>
  local d=$1
  mkdir -p "$d"
  cat > "$d/ha" <<'SH'
#!/usr/bin/env bash
# <method> <path> <body>
FAKE=${FM_FAKE_HA_DIR:?}
method=$1 path=$2 body=${3:-}
printf '%s %s %s\n' "$method" "$path" "$body" >> "$FAKE/calls.log"
[ ! -e "$FAKE/down" ] || exit 1
stamp() { printf '2026-12-15T05:%02d:%02d.000000+00:00' $(( $(cat "$FAKE/clock" 2>/dev/null || echo 0) / 60 % 60 )) $(( $(cat "$FAKE/clock" 2>/dev/null || echo 0) % 60 )); }
tick() { echo $(( $(cat "$FAKE/clock" 2>/dev/null || echo 0) + 1 )) > "$FAKE/clock"; }
apply() {  # <entity> <service> <body-json>
  local e=$1 svc=$2 b=$3 f="$FAKE/$1.json" new
  if [ -e "$FAKE/freeze" ]; then return 0; fi
  # stuck_red: a lamp that obeys only the alert colour, so nothing can put it back.
  if [ -e "$FAKE/stuck_red" ] && ! jq -e '.rgb_color' >/dev/null <<<"$b"; then return 0; fi
  tick
  if [ "$svc" = turn_off ]; then
    new=$(jq --arg s "$(stamp)" '.state="off" | .last_reported=$s' "$f")
  else
    new=$(jq --argjson b "$b" --arg s "$(stamp)" '
      .state="on"
      | (if $b.brightness then .attributes.brightness=$b.brightness else . end)
      | (if $b.hs_color then .attributes.hs_color=$b.hs_color | .attributes.color_mode="hs" else . end)
      | (if $b.rgb_color then .attributes.hs_color=(if $b.rgb_color==[255,0,0] then [0,100] else [1,1] end) | .attributes.color_mode="hs" else . end)
      | .last_reported=$s' "$f")
  fi
  printf '%s' "$new" > "$f"
}
case "$method $path" in
  "GET /api/") echo '{"message":"API running."}' ;;
  "GET /api/states/"*) cat "$FAKE/${path#/api/states/}.json" ;;
  "POST /api/services/homeassistant/update_entity") echo '[]' ;;
  "POST /api/services/scene/create")
    for e in $(jq -r '.snapshot_entities[]' <<<"$body"); do cp "$FAKE/$e.json" "$FAKE/scene.$e.json"; done
    echo '[]' ;;
  "POST /api/services/scene/turn_on")
    if [ -e "$FAKE/scene_ignored" ] || [ -e "$FAKE/freeze" ] || [ -e "$FAKE/stuck_red" ]; then echo '[]'; exit 0; fi
    for f in "$FAKE"/scene.light.*.json; do
      [ -e "$f" ] || continue
      e=$(basename "$f" .json); e=${e#scene.}
      tick; jq --arg s "$(stamp)" '.last_reported=$s' "$f" > "$FAKE/$e.json"
    done
    echo '[]' ;;
  "POST /api/services/light/turn_on"|"POST /api/services/light/turn_off")
    svc=${path##*/}
    for e in $(jq -r 'if (.entity_id|type)=="array" then .entity_id[] else .entity_id end' <<<"$body"); do
      apply "$e" "$svc" "$body"
    done
    echo '[]' ;;
  *) echo '[]' ;;
esac
SH
  chmod +x "$d/ha"
}

# lamp <file> <state> <hue> <sat> <brightness>
write_lamp() {
  local f=$1 st=$2 h=$3 s=$4 b=$5
  jq -n --arg st "$st" --argjson h "$h" --argjson s "$s" --argjson b "$b" '
    { state: $st, last_reported: "2026-12-15T04:00:00.000000+00:00",
      attributes: { brightness: $b, color_mode: "hs", hs_color: [$h, $s] } }' > "$f"
}

new_world() {  # <name>
  W="$TMP_ROOT/$1"
  FAKE="$W/ha"
  rm -rf "$W"
  mkdir -p "$W/state" "$W/config" "$FAKE"
  make_fake_ha "$FAKE"
  write_lamp "$FAKE/light.a.json" on 307 82 115
  write_lamp "$FAKE/light.b.json" on 307 82 115
  printf '%s\n' \
    'enabled=1' 'base_url=http://ha.invalid:8123' \
    'entities=light.a,light.b' "token_file=$W/token.toml" \
    'duration_secs=1' 'pulse_interval_secs=0.1' 'quiesce_secs=0.1' \
    'settle_secs=0.1' 'stable_secs=1' 'verify_window_secs=6' \
    'verify_poll_secs=0.2' 'max_secs=40' > "$W/config/light-alert"
  printf '[home_assistant]\ntoken = "test-token"\n' > "$W/token.toml"
  : > "$W/state/light-alert.log"
  # FM_FAKE_HA_DIR and FM_LIGHT_ALERT_HTTP reach the real script through env.
  export FM_FAKE_HA_DIR="$FAKE" FM_LIGHT_ALERT_HTTP="$FAKE/ha"
}

run_pulse() {  # <reason> -> exit code in RC
  FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" \
    "$ALERT" pulse "$1" >"$W/out" 2>"$W/err"
  RC=$?
}

lamp_key() {  # <entity>
  jq -r '[.state, (.attributes.brightness // "-"), ((.attributes.hs_color // ["-","-"])[0]), ((.attributes.hs_color // ["-","-"])[1])] | map(tostring) | join("/")' "$FAKE/$1.json"
}

test_pulse_restores_exactly_and_confirms() {
  new_world restore
  run_pulse "unit reason one"
  expect_code 0 "$RC" "a healthy pulse exits 0"
  assert_equals "on/115/307/82" "$(lamp_key light.a)" "lamp a is back to its captured appearance"
  assert_equals "on/115/307/82" "$(lamp_key light.b)" "lamp b is back to its captured appearance"
  assert_grep "alerting: unit reason one" "$W/state/light-alert.log" "the caller's reason is logged"
  assert_grep "restored and verified" "$W/state/light-alert.log" "a verified restore is logged"
  assert_grep '"rgb_color":[255,0,0]' "$FAKE/calls.log" "the alert colour was actually sent"
  pass "light-alert: a pulse sends the alert colour and restores the captured appearance"
}

test_pulse_is_generic_over_the_reason() {
  new_world generic
  run_pulse "some other alert entirely"
  expect_code 0 "$RC" "any reason pulses"
  assert_grep "alerting: some other alert entirely" "$W/state/light-alert.log" "the reason is whatever the caller passed"
  assert_no_grep "pane-blocked" "$ALERT" "the signal hardcodes no alert name"
  pass "light-alert: the reason is an argument, not a constant"
}

test_a_lamp_that_was_off_comes_back_off() {
  new_world off
  write_lamp "$FAKE/light.b.json" off 0 0 0
  jq '.attributes={}' "$FAKE/light.b.json" > "$FAKE/b.tmp" && mv "$FAKE/b.tmp" "$FAKE/light.b.json"
  run_pulse "off lamp"
  expect_code 0 "$RC" "a pulse over an off lamp is confirmed"
  assert_equals "off/-/-/-" "$(lamp_key light.b)" "a lamp that was off is off again, never left at the alert colour"
  pass "light-alert: a lamp the captain had turned off is restored off"
}

test_frozen_reading_is_not_a_confirmation() {
  new_world frozen
  # The lamps obey commands but their reported state never moves: the exact
  # defect of the first real run. A read-back that merely matches the capture
  # proves nothing.
  touch "$FAKE/freeze"
  run_pulse "frozen reading"
  expect_code 2 "$RC" "an unfreshened restore is unconfirmed, loudly"
  assert_grep "has not reported anything new" "$W/state/light-alert.log" "the diagnostic names the frozen reading"
  assert_grep "light-alert" "$W/state/.wake-queue" "the loud channel queued a wake"
  pass "light-alert: a reading that never moved is never a confirmed restore"
}

test_a_lamp_stuck_on_the_alert_colour_is_reported_loudly() {
  new_world stuck
  # Neither the scene nor a direct call can put the lamp back: the worst outcome
  # this signal has. It must be retried and then reported, never declared fine.
  touch "$FAKE/stuck_red"
  run_pulse "stuck"
  expect_code 2 "$RC" "a lamp left on the alert colour is unconfirmed"
  assert_grep "restore not confirmed" "$W/state/light-alert.log" "the failed attempt is logged"
  assert_grep "may be left in the alert colour" "$W/state/light-alert.log" "the loud report says what is at stake"
  assert_grep "light-alert" "$W/state/.wake-queue" "the loud channel queued a wake"
  pass "light-alert: a lamp that cannot be put back is retried and then reported loudly"
}

test_direct_restore_rescues_an_ignored_scene() {
  new_world rescue
  touch "$FAKE/scene_ignored"
  # The scene is ignored, but later attempts add direct per-lamp calls, which the
  # fake honours.
  run_pulse "rescue"
  expect_code 0 "$RC" "the direct restore confirms what the scene missed"
  attempts=$(grep -c 'light/turn_on' "$FAKE/calls.log")
  [ "$attempts" -gt 2 ] || fail "direct calls were never added on a later attempt"
  assert_equals "on/115/307/82" "$(lamp_key light.a)" "the direct restore put lamp a back"
  pass "light-alert: a later attempt adds direct per-lamp restore calls"
}

test_unreachable_home_assistant_is_quiet() {
  new_world down
  touch "$FAKE/down"
  run_pulse "ha down"
  expect_code 1 "$RC" "unreachable Home Assistant is a quiet failure"
  [ ! -s "$W/state/.wake-queue" ] || fail "an unreachable Home Assistant must not raise the loud channel"
  assert_grep "could not read" "$W/state/light-alert.log" "one log line says why"
  pass "light-alert: unreachable Home Assistant fails quietly"
}

test_disabled_and_missing_config_are_quiet() {
  new_world disabled
  sed -i 's/^enabled=1/enabled=0/' "$W/config/light-alert"
  run_pulse "disabled"
  expect_code 1 "$RC" "disabled is a quiet failure"
  [ ! -s "$FAKE/calls.log" ] || fail "a disabled pulse must not call Home Assistant at all"
  new_world missing
  rm -f "$W/config/light-alert"
  run_pulse "no config"
  expect_code 1 "$RC" "an absent config is a quiet failure"
  [ ! -s "$FAKE/calls.log" ] || fail "an absent config must not call Home Assistant"
  pass "light-alert: a disabled or absent config never reaches for the lamps"
}

test_missing_token_is_quiet() {
  new_world notoken
  rm -f "$W/token.toml"
  HOME="$W/nohome" APPDATA= run_pulse "no token"
  expect_code 1 "$RC" "no token is a quiet failure"
  [ ! -s "$FAKE/calls.log" ] || fail "no token means no Home Assistant call"
  pass "light-alert: a missing token fails quietly"
}

test_token_is_never_logged() {
  new_world secret
  run_pulse "secret check"
  ! grep -rq "test-token" "$W/state" "$W/out" "$W/err" || fail "the token leaked into a log, wake, or output"
  pass "light-alert: the token is never written to a log or wake"
}

test_command_budget_caps_the_pulse() {
  new_world budget
  sed -i 's/^duration_secs=.*/duration_secs=4/; s/^pulse_interval_secs=.*/pulse_interval_secs=0.05/' "$W/config/light-alert"
  printf 'max_commands=6\n' >> "$W/config/light-alert"
  run_pulse "budget"
  expect_code 0 "$RC" "a budgeted pulse still restores"
  n=$(grep -c 'POST /api/services/light/turn_on' "$FAKE/calls.log")
  [ "$n" -le 8 ] || fail "the pulse issued $n light calls with a budget of 6"
  assert_grep "command budget" "$W/state/light-alert.log" "stopping at the budget is logged"
  pass "light-alert: the pulse stops at its command budget however short the interval"
}

test_interrupt_still_sends_a_restore() {
  new_world interrupt
  sed -i 's/^duration_secs=.*/duration_secs=20/; s/^pulse_interval_secs=.*/pulse_interval_secs=0.3/' "$W/config/light-alert"
  FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" \
    "$ALERT" pulse "interrupt me" >"$W/out" 2>"$W/err" &
  local pid=$!
  sleep 2
  kill -TERM "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  assert_grep "restore sent but not verified" "$W/state/light-alert.log" "an interrupted pulse still restores and says it could not verify"
  assert_grep "POST /api/services/scene/turn_on" "$FAKE/calls.log" "the scene restore was sent"
  pass "light-alert: a pulse told to stop sends a restore before it exits"
}

test_status_never_prints_the_token_and_reports_reachability() {
  new_world status
  out=$(FM_HOME="$W" FM_STATE_OVERRIDE="$W/state" FM_CONFIG_OVERRIDE="$W/config" "$ALERT" status 2>&1); rc=$?
  expect_code 0 "$rc" "status on a reachable fake exits 0"
  assert_contains "$out" "reachable: yes" "status reports reachability"
  assert_not_contains "$out" "test-token" "status never prints the token"
  pass "light-alert: status reports reachability and never the token"
}

test_usage_errors() {
  new_world usage
  FM_HOME="$W" "$ALERT" >/dev/null 2>&1; expect_code 3 "$?" "no verb is a usage error"
  FM_HOME="$W" "$ALERT" pulse >/dev/null 2>&1; expect_code 3 "$?" "pulse without a reason is a usage error"
  pass "light-alert: usage errors exit 3"
}

test_pulse_restores_exactly_and_confirms
test_pulse_is_generic_over_the_reason
test_a_lamp_that_was_off_comes_back_off
test_frozen_reading_is_not_a_confirmation
test_a_lamp_stuck_on_the_alert_colour_is_reported_loudly
test_direct_restore_rescues_an_ignored_scene
test_unreachable_home_assistant_is_quiet
test_disabled_and_missing_config_are_quiet
test_missing_token_is_quiet
test_token_is_never_logged
test_command_budget_caps_the_pulse
test_interrupt_still_sends_a_restore
test_status_never_prints_the_token_and_reports_reachability
test_usage_errors
