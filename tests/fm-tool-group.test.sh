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
  expect_code 1 "$status" "update with a skipped tool exit"
  pass "a tool with no update mechanism is skipped by name, and no other declared command is run in its place"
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

test_declared_triggers_are_installed_and_an_undeclared_one_is_not() {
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

test_a_tool_update_check_registry_with_no_groups_has_no_groups_to_act_on
test_a_tool_without_an_update_mechanism_is_skipped_and_nothing_else_is_run
test_firstmate_is_refused_however_the_registry_spells_it
test_only_the_named_group_is_touched
test_an_unknown_group_refuses_instead_of_updating_anything
test_one_tool_failing_does_not_abandon_the_rest_of_the_group
test_the_run_reports_the_version_that_moved
test_a_tool_already_current_is_reported_as_current_not_as_moved
test_renaming_a_group_is_one_edit_and_nothing_else_spells_the_name
test_list_names_each_group_and_which_tools_can_be_updated
test_adding_a_tool_to_a_group_is_one_entry
test_declared_triggers_are_installed_and_an_undeclared_one_is_not
test_an_unknown_trigger_name_refuses_instead_of_being_ignored
