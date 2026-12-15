#!/usr/bin/env bash
# Tests for fm-tool-group.sh, the named group of watched tools.
#
# The case that matters most is what the command refuses to do. A group update
# changes installed tooling with no per-tool approval, so every boundary it draws
# has to hold under test rather than under review: it must touch only the named
# group, run only an update a tool actually declares, and never update firstmate
# itself whatever the registry says.
#
# test_a_tool_without_an_update_mechanism_is_skipped_and_nothing_else_is_run is
# the regression that caught a real defect. The record stream grew a field, and
# the update action still read one field too few, so every tool's trailing field
# landed in the variable holding its update command. A tool that declared no
# update then ran its neighbouring field as a command. Asserting the skip message
# alone does not catch that, so the case gives the tool a declared field whose
# command would leave a marker behind, and asserts the marker never appears.
#
# The fixtures use synthetic command names and their own temporary directories,
# so no case updates, probes, or otherwise touches a tool installed on this host.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GROUP="$ROOT/bin/fm-tool-group.sh"
TMP_ROOT=$(fm_test_tmproot fm-tool-group)

# A command name that cannot exist on this host.
TOOL=omni-fixture

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/config" "$home/state"
  printf '%s\n' "$home"
}

# make_copy <dir> <command> <version-output>: an executable that answers
# --version with the given text and nothing else.
make_copy() {
  local dir=$1 command_name=$2 text=$3
  mkdir -p "$dir"
  cat > "$dir/$command_name" <<SH
#!/usr/bin/env bash
printf '%s\n' '$text'
SH
  chmod 0755 "$dir/$command_name"
}

write_config() {
  local home=$1
  shift
  printf '%s\n' "$*" > "$home/config/watched-tools.json"
}

fixture_path() {
  printf '%s:%s\n' "$1" "$PATH"
}

# run_group <home> <path> <out> <args...>
run_group() {
  local home=$1 path=$2 out=$3
  shift 3
  local status=0
  env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    PATH="$path" "$GROUP" "$@" >"$out" 2>&1 || status=$?
  printf '%s\n' "$status"
}

# --- the refusals -----------------------------------------------------------

test_a_tool_without_an_update_mechanism_is_skipped_and_nothing_else_is_run() {
  local home dir out report status marker
  home=$(make_home no-mechanism)
  dir="$TMP_ROOT/no-mechanism/bin"
  marker="$TMP_ROOT/no-mechanism/latest-was-run"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # The tool declares a published-version source and no update command. That
  # source must never be run by an update: it is a question, not a repair.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"ghost\",\"command\":\"$TOOL\",\"latest\":{\"run\":[\"touch\",\"$marker\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")

  assert_contains "$report" "ghost skipped" "a tool with no update mechanism was not reported as skipped"
  assert_contains "$report" "no update mechanism is configured" "the skip did not say why it skipped"
  assert_absent "$marker" "the update ran a command the tool never declared as its update, so the record fields are misread"
  # A tool that cannot be auto-updated is how the registry says so, not something
  # that went wrong, so a group whose only such tool was skipped is a clean run.
  # Reporting failure on every routine run is how a routine gets ignored.
  expect_code 0 "$status" "update whose only tool is a deliberate skip exit"
  assert_contains "$report" "1 skipped" "the summary did not say how many tools were skipped"
  pass "a tool with no update mechanism is skipped by name, costs no failure, and no other declared command is run in its place"
}

test_a_skip_is_counted_apart_from_a_failure_in_a_mixed_group() {
  local home dir out report status updated
  # The shape the captain's own group has: one tool that updates, one that is
  # deliberately detect-and-notify-only, and one whose update really failed. The
  # run must be non-zero for the failure alone, and the skip must stay a skip.
  home=$(make_home mixed)
  dir="$TMP_ROOT/mixed/bin"
  updated="$TMP_ROOT/mixed/updated-ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"works\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$updated\"]}},
    {\"name\":\"nixpinned\",\"command\":\"$TOOL\"},
    {\"name\":\"breaks\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"false\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")

  assert_present "$updated" "the updatable tool in a mixed group was not updated"
  assert_contains "$report" "nixpinned skipped" "the deliberately non-updatable tool was not named as a skip"
  assert_contains "$report" "breaks failed" "the tool whose update failed was not named as a failure"
  assert_not_contains "$report" "nixpinned failed" "a deliberate skip was folded into the failure count"
  assert_contains "$report" "1 of group g needed attention, 1 skipped" \
    "the summary did not separate the one real failure from the one deliberate skip"
  expect_code 1 "$status" "update with one real failure exit"
  pass "a deliberate skip is counted apart from a real failure, and only the failure makes the run non-zero"
}

test_a_declared_restart_and_verification_run_in_order_after_the_update() {
  local home dir out report status log
  # The omniroute shape. Installing the package is not enough: the running
  # gateway keeps serving the old build until it is restarted, and an update
  # that did not take effect recreates the outage this tooling exists to catch.
  home=$(make_home restart-verify)
  dir="$TMP_ROOT/restart-verify/bin"
  log="$TMP_ROOT/restart-verify/steps.log"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # One recorder, called with its own step name, so the order the steps actually
  # ran in is read back from the log rather than assumed.
  cat > "$dir/omni-step" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> '$log'
SH
  chmod 0755 "$dir/omni-step"
  : > "$log"
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"omni\",\"command\":\"$TOOL\",\"update\":{
      \"run\":[\"omni-step\",\"install\"],
      \"restart\":[\"omni-step\",\"restart\"],
      \"verify\":[\"omni-step\",\"verify\"]
    }}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  expect_code 0 "$status" "update with a restart and a verification exit"
  assert_equals "$(printf 'install\nrestart\nverify')" "$(cat "$log")" \
    "the update, restart, and verification did not all run in the declared order"

  # A verification that fails is a failed update, however well the install went:
  # the package moved and the service is still serving the old build.
  home=$(make_home verify-fails)
  dir="$TMP_ROOT/verify-fails/bin"
  log="$TMP_ROOT/verify-fails/steps.log"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  cat > "$dir/omni-step" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> '$log'
SH
  chmod 0755 "$dir/omni-step"
  : > "$log"
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"omni\",\"command\":\"$TOOL\",\"update\":{
      \"run\":[\"omni-step\",\"install\"],
      \"restart\":[\"omni-step\",\"restart\"],
      \"verify\":[\"false\"]
    }}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")
  assert_equals "$(printf 'install\nrestart')" "$(cat "$log")" \
    "the install and restart did not both run before the verification"
  assert_contains "$report" "omni failed" "a tool whose verification failed was not reported as a failure"
  assert_contains "$report" "verification" "the failure does not name the step that failed"
  expect_code 1 "$status" "update whose verification failed exit"
  pass "a declared restart and verification run in order after the update, and a failing verification is a failed update"
}

test_firstmate_is_refused_however_the_registry_spells_it() {
  local home out report status marker
  home=$(make_home firstmate)
  marker="$TMP_ROOT/firstmate/update-ran"
  # Spelled with a redundant path segment on purpose: the refusal is on the
  # resolved path, so a registry cannot get around it by respelling the repo.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"firstmate\",\"git\":{\"repo\":\"$ROOT/./\"},\"update\":{\"run\":[\"touch\",\"$marker\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$PATH" "$out" update g)
  report=$(cat "$out")

  assert_contains "$report" "firstmate refused" "firstmate was not refused by the group update"
  assert_contains "$report" "/updatefirstmate" "the refusal does not name what owns updating firstmate"
  assert_absent "$marker" "the group update ran firstmate's own update command"
  expect_code 1 "$status" "update that refused firstmate exit"
  pass "firstmate is refused by resolved path, not by name, and its update never runs"
}

test_only_the_named_group_is_touched() {
  local home dir out report status mine theirs
  home=$(make_home one-group)
  dir="$TMP_ROOT/one-group/bin"
  mine="$TMP_ROOT/one-group/mine-ran"
  theirs="$TMP_ROOT/one-group/theirs-ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[
    {\"name\":\"wanted\",\"tools\":[{\"name\":\"mine\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$mine\"]}}]},
    {\"name\":\"other\",\"tools\":[{\"name\":\"theirs\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$theirs\"]}}]}
  ]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update wanted)
  report=$(cat "$out")

  assert_present "$mine" "the named group's tool was not updated"
  assert_absent "$theirs" "a tool outside the named group was updated"
  assert_not_contains "$report" "theirs" "a tool outside the named group was even reported on"
  expect_code 0 "$status" "update of a group that fully succeeded exit"
  pass "only the named group is updated, and another group is never touched"
}

test_an_unknown_group_refuses_instead_of_updating_anything() {
  local home dir out status ran
  home=$(make_home unknown-group)
  dir="$TMP_ROOT/unknown-group/bin"
  ran="$TMP_ROOT/unknown-group/ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"real\",\"tools\":[
    {\"name\":\"t\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$ran\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update nosuchgroup)
  assert_contains "$(cat "$out")" "no group named nosuchgroup" "an unknown group was not named in the refusal"
  assert_absent "$ran" "an unknown group name still updated something"
  expect_code 1 "$status" "update of an unknown group exit"
  pass "an unknown group name refuses and updates nothing"
}

# --- the run ----------------------------------------------------------------

test_one_tool_failing_does_not_abandon_the_rest_of_the_group() {
  local home dir out report status later
  home=$(make_home keep-going)
  dir="$TMP_ROOT/keep-going/bin"
  later="$TMP_ROOT/keep-going/later-ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # The failing tool is declared first on purpose: a run that stops at the first
  # failure would never reach the second.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"breaks\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"false\"]}},
    {\"name\":\"later\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$later\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")

  assert_contains "$report" "breaks failed" "the failing tool was not reported as failed"
  assert_present "$later" "a tool after the failing one was never updated, so one failure abandoned the group"
  assert_contains "$report" "later" "the run did not report the tool it updated after the failure"
  expect_code 1 "$status" "update with one failing tool exit"
  pass "one tool's failure is reported and the rest of the group is still updated"
}

test_the_run_reports_the_version_that_moved() {
  local home dir out report status
  home=$(make_home moved)
  dir="$TMP_ROOT/moved/bin"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # The update replaces the copy with a newer one, which is what a real update
  # does, so the reported before and after come from asking the tool twice. The
  # updater sits on the fixture PATH because an update command must name a bare
  # executable, never a path the registry spelled out.
  cat > "$dir/omni-bump" <<SH
#!/usr/bin/env bash
printf '%s\n' '#!/usr/bin/env bash' "printf '%s\\\\n' 'omni 2.0.0'" > '$dir/$TOOL'
chmod 0755 '$dir/$TOOL'
SH
  chmod 0755 "$dir/omni-bump"
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"omni\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"omni-bump\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")

  assert_contains "$report" "omni 1.0.0 -> 2.0.0" "the run did not report the version that actually moved"
  expect_code 0 "$status" "update that moved a version exit"
  pass "the run reports the version each tool moved from and to"
}

test_a_tool_already_current_is_reported_as_current_not_as_moved() {
  local home dir out report status
  home=$(make_home current)
  dir="$TMP_ROOT/current/bin"
  make_copy "$dir" "$TOOL" 'omni 3.1.0'
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"omni\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"true\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  report=$(cat "$out")
  assert_contains "$report" "omni already current at 3.1.0" "a tool whose version did not move was not reported as current"
  assert_not_contains "$report" "->" "a tool that did not move was reported as having moved"
  expect_code 0 "$status" "update of an already current group exit"
  pass "a tool whose version did not move is reported as already current"
}

# --- naming -----------------------------------------------------------------

test_renaming_a_group_is_one_edit_and_nothing_else_spells_the_name() {
  local home dir out status ran
  home=$(make_home rename)
  dir="$TMP_ROOT/rename/bin"
  ran="$TMP_ROOT/rename/ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"nixOS\",\"tools\":[
    {\"name\":\"t\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$ran\"]}}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update nixOS)
  expect_code 0 "$status" "update under the first name exit"
  assert_present "$ran" "the group did not update under its first name"
  rm -f "$ran"

  # One edit, of the one place the name is written.
  sed -i 's/"nixOS"/"podleTools"/' "$home/config/watched-tools.json"

  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update podleTools)
  expect_code 0 "$status" "update under the new name exit"
  assert_present "$ran" "the group did not update under its new name after a single edit"

  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update nixOS)
  expect_code 1 "$status" "update under the old name exit"
  assert_contains "$(cat "$out")" "no group named nixOS" "the old group name still resolved after the rename"
  pass "renaming a group is one edit, and no other place holds the old name"
}

test_list_names_each_group_and_which_tools_can_be_updated() {
  local home dir out report status
  home=$(make_home listing)
  dir="$TMP_ROOT/listing/bin"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"nixOS\",\"tools\":[
    {\"name\":\"withupdate\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"true\"]}},
    {\"name\":\"without\",\"command\":\"$TOOL\"}
  ]}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" list)
  report=$(cat "$out")
  expect_code 0 "$status" "list exit"
  assert_contains "$report" "nixOS" "the listing does not name the group"
  assert_contains "$report" "withupdate (update: true)" "the listing does not say how a tool is updated"
  assert_contains "$report" "without (no update mechanism configured)" "the listing does not flag a tool that cannot be updated"
  pass "the listing names each group, its tools, and which of them can be updated"
}

# --- adding a tool ----------------------------------------------------------

test_adding_a_tool_to_a_group_is_one_entry() {
  local home dir out status first second
  home=$(make_home adding)
  dir="$TMP_ROOT/adding/bin"
  first="$TMP_ROOT/adding/first-ran"
  second="$TMP_ROOT/adding/second-ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"first\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$first\"]}}
  ]}]}"
  out="$home/out.txt"
  # The whole edit: one more entry in the group's own tools list. Nothing else
  # in the registry, and nothing in any script, learns the new tool's name.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"first\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$first\"]}},
    {\"name\":\"second\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$second\"]}}
  ]}]}"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update g)
  expect_code 0 "$status" "update after adding a tool exit"
  assert_present "$first" "the tool that was already in the group stopped being updated"
  assert_present "$second" "the tool added as one entry was not updated"
  pass "adding a tool to a group is one entry, and the group update picks it up"
}

# --- triggers ---------------------------------------------------------------

# unit_value <unit-file> <section> <key>: the settings a systemd unit carries for
# one key, read as systemd itself reads them - by section, by key, ignoring
# comments and blank lines - so these cases assert what the unit means rather
# than which bytes it holds. A key systemd allows more than once, such as
# Environment, prints one value per line.
unit_value() {
  local file=$1 section=$2 key=$3
  awk -v want="$section" -v key="$key" '
    /^[[:space:]]*(#|;)/ { next }
    /^[[:space:]]*\[.*\][[:space:]]*$/ {
      current = $0
      sub(/^[[:space:]]*\[/, "", current)
      sub(/\][[:space:]]*$/, "", current)
      next
    }
    current == want {
      eq = index($0, "=")
      if (eq == 0) next
      k = substr($0, 1, eq - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
      if (k == key) { print substr($0, eq + 1) }
    }
  ' "$file"
}

# A systemctl that records what it was asked to do and does nothing, so a case
# can drive `triggers install` without enabling a live unit on the host.
make_systemctl_stub() {
  local dir=$1 log=$2
  mkdir -p "$dir"
  cat > "$dir/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$log'
SH
  chmod 0755 "$dir/systemctl"
}

test_triggers_install_writes_the_unit_the_registry_declares() {
  local home dir units log status out service timer
  # `triggers install` is what turns the declaration into something that fires.
  # The units are the machine-consumed artifact, so each setting is read back by
  # section and key: a wrong OnCalendar, a lost PATH, or an ExecStart pointing
  # somewhere else all ship green against the status branch alone.
  home=$(make_home install-triggers)
  dir="$TMP_ROOT/install-triggers/bin"
  units="$TMP_ROOT/install-triggers/units"
  log="$TMP_ROOT/install-triggers/systemctl.log"
  mkdir -p "$units"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  make_systemctl_stub "$dir" "$log"
  : > "$log"
  # Only the daily trigger is declared, so only its unit may be written.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[{\"name\":\"t\",\"command\":\"$TOOL\"}]}],
    \"triggers\":{\"daily\":{\"at\":\"07:30\"}}}"
  out="$home/out.txt"
  status=0
  env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    FM_SYSTEMD_USER_DIR_OVERRIDE="$units" PATH="$(fixture_path "$dir")" \
    "$GROUP" triggers install >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "triggers install exit"

  service="$units/fm-tool-update-scan.service"
  timer="$units/fm-tool-update-scan.timer"
  assert_present "$service" "the install wrote no service unit for the scan to run"
  assert_present "$timer" "the declared daily trigger wrote no timer unit"
  assert_absent "$units/fm-tool-update-scan-herdr.path" \
    "an undeclared trigger had its unit written anyway"

  # systemd's own calendar spelling for 07:30 every day.
  assert_equals '*-*-* 07:30:00' "$(unit_value "$timer" Timer OnCalendar)" \
    "the timer does not fire at the time the registry declares"
  assert_equals 'fm-tool-update-scan.service' "$(unit_value "$timer" Timer Unit)" \
    "the timer does not start the scan service"
  assert_equals 'timers.target' "$(unit_value "$timer" Install WantedBy)" \
    "the timer would not be pulled in by the timer target"
  assert_equals "$(cd "$ROOT/bin" && pwd)/fm-tool-group.sh scan" "$(unit_value "$service" Service ExecStart)" \
    "the service does not run the scan this command owns"
  assert_equals 'oneshot' "$(unit_value "$service" Service Type)" \
    "the scan service is not a oneshot"
  # The PATH the install ran with, so a scheduled scan sees the tools the
  # captain's own shell sees rather than a systemd user service's bare default.
  assert_contains "$(unit_value "$service" Service Environment)" "\"PATH=$(fixture_path "$dir")\"" \
    "the unit does not record the PATH the install ran with"
  assert_contains "$(unit_value "$service" Service Environment)" "\"FM_HOME=$home\"" \
    "the unit does not record the home the scan belongs to"

  assert_grep 'daemon-reload' "$log" "the install did not reload the user service manager"
  assert_grep 'enable --now fm-tool-update-scan.timer' "$log" "the declared timer was never enabled"
  assert_no_grep 'enable --now fm-tool-update-scan-herdr.path' "$log" "an undeclared trigger was enabled"
  pass "triggers install writes and enables exactly the unit the registry declares"
}

test_declared_triggers_are_reported_by_status_and_an_undeclared_one_is_not() {
  local home dir out units status
  home=$(make_home triggers)
  dir="$TMP_ROOT/triggers/bin"
  units="$TMP_ROOT/triggers/units"
  mkdir -p "$units"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # Only the daily trigger is declared, so only its unit may be written.
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[{\"name\":\"t\",\"command\":\"$TOOL\"}]}],
    \"triggers\":{\"daily\":{\"at\":\"07:30\"}}}"
  out="$home/out.txt"
  status=0
  env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    FM_SYSTEMD_USER_DIR_OVERRIDE="$units" PATH="$(fixture_path "$dir")" \
    "$GROUP" triggers status >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "triggers status exit"
  assert_contains "$(cat "$out")" "fm-tool-update-scan.timer declared, not installed" \
    "a declared but uninstalled trigger was not reported as declared"
  assert_not_contains "$(cat "$out")" "fm-tool-update-scan-herdr.path" \
    "an undeclared trigger was reported as if it were declared"
  pass "only the triggers the registry declares are reported, and an undeclared one is not"
}

test_an_unknown_trigger_name_refuses_instead_of_being_ignored() {
  local home dir out status
  home=$(make_home bad-trigger)
  dir="$TMP_ROOT/bad-trigger/bin"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[{\"name\":\"t\",\"command\":\"$TOOL\"}]}],
    \"triggers\":{\"windows-logon\":{}}}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" list)
  expect_code 1 "$status" "list with an unknown trigger exit"
  assert_contains "$(cat "$out")" "windows-logon is not a known trigger" \
    "an unknown trigger name was accepted instead of refused"
  pass "an unknown trigger name is refused by name rather than silently ignored"
}

test_a_trigger_fired_scan_sweeps_with_its_own_bounds_not_the_watchers() {
  local home dir out report status slow
  # The check's defaults are sized for a watcher that runs it as a direct child.
  # A trigger-fired scan has no such parent, and inheriting those bounds is how
  # a sweep gets cut short, reports a probe as unanswered, never reports the
  # tool as behind, and leaves the group silently falling behind - the omniroute
  # failure this tooling exists to end.
  home=$(make_home scan-bounds)
  dir="$TMP_ROOT/scan-bounds/bin"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # Slower than the check's default 5s probe bound, faster than the scan's 10s.
  slow="$dir/omni-latest"
  cat > "$slow" <<'SH'
#!/usr/bin/env bash
sleep 6
printf 'omni 2.0.0\n'
SH
  chmod 0755 "$slow"
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"omni\",\"command\":\"$TOOL\",\"latest\":{\"run\":[\"omni-latest\"]}}
  ]}]}"
  out="$home/out.txt"

  # Control: the same registry swept the way a watcher poll sweeps it. The probe
  # outlives the 5s bound and the oversized budget is cut to fit the watcher.
  status=0
  env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    PATH="$(fixture_path "$dir")" FM_TOOL_UPDATE_INTERVAL=0 FM_CHECK_TIMEOUT=30 \
    FM_WINDOWS_TOAST_BIN="$home/no-toast" FM_TOOL_UPDATE_BUDGET_SECS=60 "$ROOT/bin/fm-tool-update-check.sh" check >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "watcher-shaped check exit"
  report=$(cat "$out")
  assert_contains "$report" "sweep budget 60s cut to 27s" \
    "the control sweep was not cut by the watcher bound, so this case proves nothing"
  assert_contains "$report" "the published version source did not answer" \
    "the control probe answered inside the watcher's bound, so this case proves nothing"

  # The trigger path: the same probe answers, the update is reported, and the
  # budget is not cut, with the same ambient settings the control used.
  rm -f "$home/state/.tool-updates"
  status=0
  env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    PATH="$(fixture_path "$dir")" FM_CHECK_TIMEOUT=30 FM_TOOL_UPDATE_BUDGET_SECS=60 \
    FM_WINDOWS_TOAST_BIN="$home/no-toast" "$GROUP" scan >"$out" 2>&1 || status=$?
  expect_code 0 "$status" "trigger-fired scan exit"
  report=$(cat "$out")
  assert_contains "$report" "omni update available: 2.0.0 is published and 1.0.0 is installed" \
    "the trigger-fired scan inherited the watcher's probe bound and never saw the published version"
  assert_not_contains "$report" "sweep budget" \
    "the trigger-fired scan reported a budget cut, so its sweep budget is still bounded by the watcher timeout"
  pass "a trigger-fired scan sweeps with its own bounds and reports no budget cut"
}

test_a_tool_update_check_registry_with_no_groups_has_no_groups_to_act_on() {
  local home dir out status
  home=$(make_home ungrouped)
  dir="$TMP_ROOT/ungrouped/bin"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  # The shape every existing home already has: tools, no groups at all.
  write_config "$home" "{\"tools\":[{\"name\":\"t\",\"command\":\"$TOOL\"}]}"
  out="$home/out.txt"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" list)
  expect_code 0 "$status" "list of an ungrouped registry exit"
  assert_contains "$(cat "$out")" "no groups are configured" \
    "a registry with no groups did not say so"
  status=$(run_group "$home" "$(fixture_path "$dir")" "$out" update t)
  expect_code 1 "$status" "update naming a tool rather than a group exit"
  assert_contains "$(cat "$out")" "no group named t" \
    "a tool name was accepted as a group name"
  pass "a registry with no groups keeps working and offers the group update nothing to act on"
}

test_a_zero_or_malformed_update_bound_is_refused_before_anything_runs() {
  local home dir out status marker var value
  home=$(make_home bad-bound)
  dir="$TMP_ROOT/bad-bound/bin"
  marker="$TMP_ROOT/bad-bound/update-ran"
  make_copy "$dir" "$TOOL" 'omni 1.0.0'
  write_config "$home" "{\"groups\":[{\"name\":\"g\",\"tools\":[
    {\"name\":\"t\",\"command\":\"$TOOL\",\"update\":{\"run\":[\"touch\",\"$marker\"]}}
  ]}]}"
  out="$home/out.txt"
  for var in FM_TOOL_UPDATE_RUN_SECS FM_TOOL_UPDATE_VERSION_SECS; do
    for value in 0 abc -5; do
      status=0
      env FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
        PATH="$(fixture_path "$dir")" "$var=$value" "$GROUP" update g >"$out" 2>&1 || status=$?
      expect_code 2 "$status" "$var=$value exit"
      assert_contains "$(cat "$out")" "$var must be a whole number" "$var=$value gave no reason"
      assert_absent "$marker" "$var=$value still ran the update with no usable bound"
    done
  done
  pass "a zero, negative, or non-numeric update bound is refused before any update runs"
}

test_a_tool_update_check_registry_with_no_groups_has_no_groups_to_act_on
test_a_zero_or_malformed_update_bound_is_refused_before_anything_runs
test_a_tool_without_an_update_mechanism_is_skipped_and_nothing_else_is_run
test_a_skip_is_counted_apart_from_a_failure_in_a_mixed_group
test_a_declared_restart_and_verification_run_in_order_after_the_update
test_firstmate_is_refused_however_the_registry_spells_it
test_only_the_named_group_is_touched
test_an_unknown_group_refuses_instead_of_updating_anything
test_one_tool_failing_does_not_abandon_the_rest_of_the_group
test_the_run_reports_the_version_that_moved
test_a_tool_already_current_is_reported_as_current_not_as_moved
test_renaming_a_group_is_one_edit_and_nothing_else_spells_the_name
test_list_names_each_group_and_which_tools_can_be_updated
test_adding_a_tool_to_a_group_is_one_entry
test_triggers_install_writes_the_unit_the_registry_declares
test_declared_triggers_are_reported_by_status_and_an_undeclared_one_is_not
test_an_unknown_trigger_name_refuses_instead_of_being_ignored
test_a_trigger_fired_scan_sweeps_with_its_own_bounds_not_the_watchers
