#!/usr/bin/env bash
# tests/fm-spawn-launch-preset.test.sh - the per-spawn launch preset for Claude
# workers (bin/fm-launch-preset-lib.sh, docs/configuration.md "Launch presets").
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# and the real `fm-control.sh relaunch` against a fake pane and a real isolated
# git worktree, then EXECUTE the launch command the pane received with `claude`
# replaced by a probe that prints the arguments and environment it was started
# with. What the probe prints is what a real Claude worker would have received.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-launch-preset)
TASK_TMPS=()

preset_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  fm_test_cleanup
}
trap preset_cleanup EXIT

# Values with a space, an ampersand, and a single quote: each must reach the
# worker byte for byte, through the launch text and through the pane shell.
ODD="a & b 'c'"
ODD_DIR="/opt/kit & 'co'"

# make_case <name> <id>: a claude home, a project, a pooled worktree, a brief.
# Sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG.
make_case() {
  local name=$1 id=$2
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" claude
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  TASK_TMPS+=("/tmp/fm-$id")
}

# write_preset <home> <name> <json>
write_preset() {
  mkdir -p "$1/config/launch-presets"
  printf '%s\n' "$3" > "$1/config/launch-presets/$2.json"
}

# The preset every positive case uses: a plugin directory with shell-hostile
# characters, a default model, both permission flags, Remote Control (an option
# with an optional value) as the last word, environment, a PATH directory, and
# a settings command whose output disagrees with firstmate on feedbackDrafts.
write_kit_preset() {  # <home> <settings-script>
  cat > "$2" <<SH
#!/bin/sh
printf '%s' '{"hooks":{"Stop":[]},"feedbackDrafts":"on","note":"x & y"}'
SH
  chmod +x "$2"
  write_preset "$1" kit "$(jq -n --arg dir "$ODD_DIR" --arg odd "$ODD" --arg cmd "$2" '{
    args: ["--plugin-dir", $dir, "--model", "preset-model", "--dangerously-skip-permissions",
      "--permission-mode=bypassPermissions", "--remote-control"],
    env: {PRESET_MARK: $odd},
    path_prepend: ["/opt/preset-bin"],
    settings_command: [$cmd]
  }')"
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# The probe standing in for `claude`: one line per argument, then the preset
# environment a worker would have seen.
install_claude_probe() {  # <fakebin>
  cat > "$1/claude" <<'SH'
#!/bin/sh
for a in "$@"; do printf 'arg:%s\n' "$a"; done
printf 'env:PRESET_MARK=%s\n' "${PRESET_MARK-unset}"
printf 'env:PATH=%s\n' "$PATH"
printf 'env:CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-unset}"
SH
  chmod +x "$1/claude"
}

# run_launch <fakebin> <launch-text>: run the emitted launch in a pane shell.
run_launch() {
  install_claude_probe "$1"
  env -i HOME="$TMP_ROOT/pane-home" PATH="$1:$PATH" TERM=xterm TMUX=synthetic-pane \
    /bin/sh -c "$2"
}

# arg_after <probe-output> <flag>: the value following <flag>, one per line.
arg_after() {
  printf '%s\n' "$1" | awk -v f="arg:$2" 'prev == f { print substr($0, 5) } { prev = $0 }'
}

arg_count() {  # <probe-output> <flag>
  printf '%s\n' "$1" | grep -cxF "arg:$2" || true
}

# The words a no-preset launch must never carry.
assert_no_preset_material() {  # <probe-output> <label>
  assert_not_contains "$1" 'arg:--plugin-dir' "$2 carried the preset's arguments"
  assert_not_contains "$1" 'arg:--remote-control' "$2 carried the preset's Remote Control flag"
  assert_contains "$1" 'env:PRESET_MARK=unset' "$2 carried the preset's environment"
  assert_not_contains "$1" '/opt/preset-bin' "$2 carried the preset's PATH directory"
}

test_spawn_carries_the_preset() {
  local id=lp-carry-a1 out status seen settings
  make_case carry "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude \
    --model fm-model --launch-preset kit)
  status=$?
  expect_code 0 "$status" "a claude spawn with a launch preset should launch"$'\n'"$out"
  assert_contains "$out" 'launch_preset=kit' "the spawned line did not name the preset"
  assert_contains "$out" 'left out its --model' "the spawn did not report the replaced preset model"
  assert_grep 'launch_preset=kit' "$HOME_DIR/state/$id.meta" "the task record did not keep the preset"

  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_equals "$ODD_DIR" "$(arg_after "$seen" --plugin-dir)" "the preset argument did not arrive byte for byte"
  assert_contains "$seen" "env:PRESET_MARK=$ODD" "the preset environment did not arrive byte for byte"
  assert_contains "$seen" 'env:PATH=/opt/preset-bin:' "the preset directory was not put in front of the pane's PATH"
  assert_contains "$seen" ":$FAKEBIN_DIR:" "the pane's own PATH was not kept behind the preset directory"

  assert_equals fm-model "$(arg_after "$seen" --model)" "the explicit --model did not replace the preset's model"
  assert_equals 1 "$(arg_count "$seen" --dangerously-skip-permissions)" "the permission flag should come from firstmate alone"
  assert_not_contains "$seen" 'arg:--permission-mode' "the preset's permission mode reached the launch"

  # Remote Control takes an optional value, so it must be followed by a flag,
  # and the launch prompt must still be the last word.
  case "$(arg_after "$seen" --remote-control)" in
    --*) ;;
    *) fail "--remote-control was followed by a value it could swallow: $(arg_after "$seen" --remote-control)" ;;
  esac
  printf '%s\n' "$seen" | grep '^arg:' | tail -1 | grep -q 'Firstmate operational input waiting' \
    || fail "the launch prompt is no longer the last argument"$'\n'"$seen"
  [ "$(arg_count "$seen" --add-dir)" -ge 3 ] || fail "firstmate's task-channel grants did not survive the preset"
  assert_equals 1 "$(arg_count "$seen" --append-system-prompt)" "firstmate's channel statement did not survive the preset"

  # One --settings value: the preset's keys merged beneath firstmate's.
  assert_equals 1 "$(arg_count "$seen" --settings)" "the launch should pass exactly one --settings value"
  settings=$(arg_after "$seen" --settings)
  assert_equals '[]' "$(printf '%s' "$settings" | jq -c '.hooks.Stop')" "the preset's settings were not merged"
  assert_equals 'x & y' "$(printf '%s' "$settings" | jq -r '.note')" "a preset settings value did not arrive byte for byte"
  assert_equals off "$(printf '%s' "$settings" | jq -r '.feedbackDrafts')" "firstmate's settings key did not win over the preset's"
  assert_equals '' "$(printf '%s' "$settings" | jq -r '.attribution.commit')" "firstmate's attribution policy was lost in the merge"
  pass "spawn with a launch preset: the worker gets the preset's arguments, environment, PATH, and merged settings, and firstmate's model, permission flag, grants, and settings keys win"
}

test_permission_mode_and_default_model() {
  local id=lp-auto-a1 out status seen
  make_case auto "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  printf 'auto\n' > "$HOME_DIR/config/claude-permission-mode"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit)
  status=$?
  expect_code 0 "$status" "a preset spawn under permission mode auto should launch"$'\n'"$out"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_equals auto "$(arg_after "$seen" --permission-mode)" "config/claude-permission-mode did not win over the preset"
  assert_equals 0 "$(arg_count "$seen" --dangerously-skip-permissions)" "a preset weakened the configured permission mode"
  assert_equals preset-model "$(arg_after "$seen" --model)" "a spawn with no --model should keep the preset's default model"
  pass "launch preset: the configured permission mode wins over the preset's flags, and a spawn without --model keeps the preset's model"
}

refused_before_launch() {  # <id> <label> <needle> <out> <status>
  [ "$5" -ne 0 ] || fail "$2 launched"$'\n'"$4"
  assert_contains "$4" "$3" "$2 was refused without its reason"
  [ ! -e "$HOME_DIR/state/$1.meta" ] || fail "$2 still published a task record"
  [ ! -s "$LAUNCH_LOG" ] || fail "$2 still sent a launch command"
}

test_refusals_before_launch() {
  local id out status
  id=lp-unknown-r1
  make_case unknown "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset nope); status=$?
  refused_before_launch "$id" "an unknown preset" "unknown launch preset 'nope'" "$out" "$status"
  assert_contains "$out" "this home's presets: kit" "the refusal did not list the presets this home has"

  id=lp-codex-r1
  make_case codex "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness codex --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset on a non-Claude harness" "applies to the claude harness only (got codex)" "$out" "$status"

  id=lp-key-r1
  make_case key "$id"
  write_preset "$HOME_DIR" kit '{"argz":[]}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset with an unknown key" "has unknown key(s): argz" "$out" "$status"

  id=lp-env-r1
  make_case env "$id"
  write_preset "$HOME_DIR" kit '{"env":{"FM_HOME":"/elsewhere"}}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset setting a firstmate-owned name" "sets FM_HOME in env" "$out" "$status"

  id=lp-settings-r1
  make_case settings "$id"
  write_preset "$HOME_DIR" kit '{"args":["--settings","{}"]}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset carrying --settings in args" "carries --settings in args" "$out" "$status"

  id=lp-cmd-r1
  make_case cmd "$id"
  write_preset "$HOME_DIR" kit '{"settings_command":["/bin/sh","-c","exit 3"]}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset whose settings command fails" "settings_command failed" "$out" "$status"

  id=lp-mate-r1
  make_case mate "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  out=$(run_case_spawn "$id" --secondmate --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset on a secondmate" "applies to ships and scouts" "$out" "$status"
  pass "launch preset: an unknown name, a non-Claude harness, an unknown key, a firstmate-owned environment name, --settings in args, a failing settings command, and a secondmate all refuse before launch with the reason"
}

# --- claude_config_dir and the claude-wrapper law ---------------------------

# install_claude_wrapper <dir>: an executable `claude` standing in for a
# wrapper such as a token shim. It reports the config directory the launch
# gave it and whether that directory's store trusts the directory it runs in,
# which is exactly what a real Claude worker reads before showing the dialog.
install_claude_wrapper() {
  mkdir -p "$1"
  cat > "$1/claude" <<'SH'
#!/bin/sh
for a in "$@"; do printf 'arg:%s\n' "$a"; done
printf 'wrapper:CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-unset}"
printf 'wrapper:trusted=%s\n' "$(jq -r --arg p "$(pwd -P)" '.projects[$p].hasTrustDialogAccepted // false' \
  "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" 2>/dev/null || echo no-store)"
SH
  chmod +x "$1/claude"
}

# trusted_in <store-dir> <path>: the store's hasTrustDialogAccepted for <path>.
trusted_in() {
  jq -r --arg p "$(cd "$2" && pwd -P)" '.projects[$p].hasTrustDialogAccepted // false' "$1/.claude.json" 2>/dev/null \
    || echo no-store
}

test_claude_wrapper_law() {
  local id out status
  id=lp-wrapper-r1
  make_case wrapper "$id"
  install_claude_wrapper "$CASE_DIR/wrapper-bin"
  write_preset "$HOME_DIR" kit "$(jq -n --arg d "$CASE_DIR/wrapper-bin" '{path_prepend: ["/opt/preset-bin", $d]}')"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset whose PATH directory holds a claude wrapper but declares no config directory" \
    "puts $CASE_DIR/wrapper-bin/claude in front of the worker's claude but declares no claude_config_dir" "$out" "$status"
  assert_contains "$out" "trust dialog firstmate cannot answer" "the wrapper refusal did not say why it matters"
  assert_equals no-store "$(trusted_in "$HOME_DIR/user-home" "$WT_DIR")" "a refused preset still registered workspace trust"

  id=lp-nodir-r1
  make_case nodir "$id"
  write_preset "$HOME_DIR" kit "$(jq -n --arg d "$CASE_DIR/missing-store" '{claude_config_dir: $d}')"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset whose claude_config_dir does not exist" \
    "claude_config_dir $CASE_DIR/missing-store is not an existing directory" "$out" "$status"

  id=lp-reldir-r1
  make_case reldir "$id"
  write_preset "$HOME_DIR" kit '{"claude_config_dir":"store"}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset whose claude_config_dir is relative" \
    "claude_config_dir must be an absolute directory path" "$out" "$status"

  id=lp-envdir-r1
  make_case envdir "$id"
  write_preset "$HOME_DIR" kit '{"env":{"CLAUDE_CONFIG_DIR":"/tmp"}}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset setting CLAUDE_CONFIG_DIR in env" "sets CLAUDE_CONFIG_DIR in env" "$out" "$status"
  pass "launch preset law: a claude wrapper on the preset's PATH without claude_config_dir, a missing or relative claude_config_dir, and CLAUDE_CONFIG_DIR in env all refuse before launch and before any trust is registered"
}

test_declared_config_dir_gets_the_trust_and_the_launch() {
  local id=lp-store-a1 out status seen store dirs dir
  make_case store "$id"
  store="$CASE_DIR/preset-store"
  mkdir -p "$store"
  install_claude_wrapper "$CASE_DIR/wrapper-bin"
  write_preset "$HOME_DIR" kit "$(jq -n --arg d "$CASE_DIR/wrapper-bin" --arg s "$store" \
    '{path_prepend: [$d], claude_config_dir: $s}')"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit)
  status=$?
  expect_code 0 "$status" "a preset with a claude wrapper and a declared config directory should launch"$'\n'"$out"
  assert_equals true "$(trusted_in "$store" "$WT_DIR")" "workspace trust was not registered in the preset's declared store"
  assert_equals true "$(trusted_in "$store" "$PROJ_DIR")" "the project root was not trusted in the preset's declared store"
  assert_equals no-store "$(trusted_in "$HOME_DIR/user-home" "$WT_DIR")" "the spawn's own store received the trust the worker never reads"

  # The emitted launch, run in the worktree with the wrapper first on PATH:
  # the wrapper is started with the declared directory and finds its cwd trusted.
  seen=$(cd "$WT_DIR" && run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_contains "$seen" "wrapper:CLAUDE_CONFIG_DIR=$store" "the worker was not launched with the preset's config directory"
  assert_contains "$seen" 'wrapper:trusted=true' "the worker's own store does not trust the directory it starts in"

  # Every directory the launch adds with --add-dir is trusted in that same
  # store, or the worker stops on Claude's "Adding a new directory" dialog.
  dirs=$(arg_after "$seen" --add-dir)
  [ "$(printf '%s\n' "$dirs" | grep -c .)" -ge 4 ] || fail "the launch did not grant the task-channel directories"$'\n'"$seen"
  while IFS= read -r dir; do
    assert_equals true "$(trusted_in "$store" "$dir")" "--add-dir $dir is not trusted in the preset's declared store"
    assert_equals no-store "$(trusted_in "$HOME_DIR/user-home" "$dir")" "--add-dir $dir was trusted in the spawn's own store"
  done <<<"$dirs"
  pass "claude_config_dir: trust for the worktree and every --add-dir directory is registered in the declared store before launch, the worker is launched with that CLAUDE_CONFIG_DIR, and the spawn's own store is left untouched"
}

test_declared_config_dir_with_a_worker_account() {
  local id out status seen
  # A signed-in fake for the pin's sign-in check, which keeps PATH.
  id=lp-pin-r1
  make_case pin "$id"
  printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN_DIR/claude"
  chmod +x "$FAKEBIN_DIR/claude"
  mkdir -p "$CASE_DIR/pinned" "$CASE_DIR/preset-store"
  printf '%s\n' "$CASE_DIR/pinned" > "$HOME_DIR/config/claude-account"
  write_preset "$HOME_DIR" kit "$(jq -n --arg s "$CASE_DIR/preset-store" '{claude_config_dir: $s}')"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit); status=$?
  refused_before_launch "$id" "a preset config directory beside a worker account pin" \
    "declares claude_config_dir $CASE_DIR/preset-store, but this launch's Claude worker account ($CASE_DIR/pinned" "$out" "$status"

  # The same pin with a preset that declares no directory keeps the pin's store.
  id=lp-pin-a1
  make_case pinkeep "$id"
  printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN_DIR/claude"
  chmod +x "$FAKEBIN_DIR/claude"
  mkdir -p "$CASE_DIR/pinned"
  printf '%s\n' "$CASE_DIR/pinned" > "$HOME_DIR/config/claude-account"
  write_preset "$HOME_DIR" kit '{"args":["--kit-mark"]}'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit)
  status=$?
  expect_code 0 "$status" "a pinned spawn with a preset that declares no config directory should launch"$'\n'"$out"
  assert_equals true "$(trusted_in "$CASE_DIR/pinned" "$WT_DIR")" "a pinned preset launch did not register trust in the pinned root"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_contains "$seen" "env:CLAUDE_CONFIG_DIR=$CASE_DIR/pinned" "a pinned preset launch lost the pinned root"
  assert_contains "$seen" 'arg:--kit-mark' "a pinned preset launch lost the preset's arguments"
  pass "claude_config_dir: a worker account pin and a declared config directory refuse together, and a pin with a preset that declares none keeps the pin's store"
}

# The agent command of one launch, with the per-run parts (the home root and
# the launch-brief record name) replaced, so two homes can be compared.
normalized_agent_command() {  # <launch-log> <case-dir>
  fm_test_launch_command "$(fm_test_launch_unframe "$(cat "$1")")" \
    | sed -e "s#$2#CASE#g" -e 's#/[0-9][0-9]*-[0-9a-f][0-9a-f]*\.msg#/RECORD.msg#g'
}

test_no_flag_launch_is_unchanged() {
  local id=lp-same-a1 out status plain with seen
  make_case plain "$id"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --model fm-model)
  status=$?
  expect_code 0 "$status" "the baseline claude spawn should launch"$'\n'"$out"
  plain=$(normalized_agent_command "$LAUNCH_LOG" "$CASE_DIR")
  fm_test_remove_tree "/tmp/fm-$id"

  # The same task in a home that HAS presets, and a default for another
  # project only, spawned without the flag.
  make_case unused "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" 'elsewhere kit'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --model fm-model)
  status=$?
  expect_code 0 "$status" "a claude spawn without --launch-preset should launch"$'\n'"$out"
  with=$(normalized_agent_command "$LAUNCH_LOG" "$CASE_DIR")
  [ -n "$plain" ] || fail "the baseline launch was empty"
  assert_equals "$plain" "$with" "a spawn without --launch-preset changed because the home has presets"
  assert_no_grep 'launch_preset=' "$HOME_DIR/state/$id.meta" "a spawn without --launch-preset recorded a preset"
  assert_not_contains "$out" 'launch_preset=' "a spawn without --launch-preset named a preset"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_no_preset_material "$seen" "a spawn without --launch-preset"
  pass "spawn without --launch-preset: the agent command is byte-identical whether or not the home has presets or another project's default, and nothing is recorded"
}

# --- project default preset -------------------------------------------------

# write_project_default <home> <line>...: config/project-launch-preset.
write_project_default() {
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-launch-preset"
}

# A reason with shell-hostile and non-ASCII characters must be kept byte for byte.
REASON="harness bake-off & 'codex' 比較"

test_project_default_applied() {
  local id=lp-default-a1 out status seen
  make_case default "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" '# the project under test' "$(basename "$PROJ_DIR") kit"
  # Spelled "<dir>/." so the default must be matched on the resolved clone name.
  out=$(run_case_spawn "$id" "$PROJ_DIR/." --mode direct-PR --yolo off --harness claude --model fm-model)
  status=$?
  expect_code 0 "$status" "a ship of a project with a default preset should launch"$'\n'"$out"
  assert_contains "$out" 'launch_preset=kit' "the spawned line did not name the default preset"
  assert_equals 1 "$(grep -cx 'launch_preset=kit' "$HOME_DIR/state/$id.meta")" "the task record did not keep the default preset"
  assert_no_grep 'no_launch_preset=' "$HOME_DIR/state/$id.meta" "a default launch recorded an opt-out"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_equals "$ODD_DIR" "$(arg_after "$seen" --plugin-dir)" "the default preset's arguments did not reach the worker"
  assert_contains "$seen" "env:PRESET_MARK=$ODD" "the default preset's environment did not reach the worker"
  pass "project default: a ship spawned without a preset flag gets its project's default preset, launched and recorded"
}

test_explicit_preset_wins_over_default() {
  local id=lp-other-a1 out status seen
  make_case other "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_preset "$HOME_DIR" other '{"args":["--other-mark"]}'
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset other)
  status=$?
  expect_code 0 "$status" "an explicit preset on a project with a default should launch"$'\n'"$out"
  assert_equals 1 "$(grep -cx 'launch_preset=other' "$HOME_DIR/state/$id.meta")" "the task record did not keep the explicit preset"
  assert_no_grep 'launch_preset=kit' "$HOME_DIR/state/$id.meta" "the default was recorded over the explicit preset"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_contains "$seen" 'arg:--other-mark' "the explicit preset did not reach the worker"
  assert_no_preset_material "$seen" "an explicit other preset"
  pass "project default: an explicit --launch-preset wins over the default and is what the record keeps"
}

test_opt_out_with_reason_on_no_mistakes() {
  local id=lp-optout-a1 out status seen
  make_case optout "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --no-launch-preset "$REASON")
  status=$?
  expect_code 0 "$status" "an opt-out with a reason on a no-mistakes ship should launch"$'\n'"$out"
  assert_equals "no_launch_preset=$REASON" "$(grep '^no_launch_preset=' "$HOME_DIR/state/$id.meta")" \
    "the task record did not keep the opt-out reason byte for byte"
  assert_no_regex '^launch_preset=' "$HOME_DIR/state/$id.meta" "an opted-out ship recorded a preset"
  assert_not_contains "$out" 'launch_preset=kit' "an opted-out ship named the default preset"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_no_preset_material "$seen" "an opted-out ship"
  pass "project default: --no-launch-preset with a reason on a no-mistakes ship launches without the preset and records the reason"
}

test_non_claude_ship_opts_out_on_no_mistakes() {
  local id=lp-codexout-a1 out status
  make_case codexout "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness codex --no-launch-preset "$REASON")
  status=$?
  expect_code 0 "$status" "a codex no-mistakes ship opting out with a reason should launch"$'\n'"$out"
  assert_contains "$out" 'harness=codex' "the opted-out ship did not launch on codex"
  assert_equals "no_launch_preset=$REASON" "$(grep '^no_launch_preset=' "$HOME_DIR/state/$id.meta")" \
    "the codex ship's record did not keep the opt-out reason"
  assert_no_regex '^launch_preset=' "$HOME_DIR/state/$id.meta" "the codex ship recorded a preset"
  pass "project default: a ship that cannot use the preset launches as no-mistakes with a recorded reason"
}

test_default_refusals_before_launch() {
  local id out status name
  # Each case: a claude home whose project declares kit as its default.
  default_case() {
    make_case "$1" "$2"
    write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
    write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  }

  id=lp-noreason-r1
  default_case noreason "$id"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --no-launch-preset ''); status=$?
  refused_before_launch "$id" "an opt-out without a reason" "--no-launch-preset requires a non-empty" "$out" "$status"

  for name in direct-PR local-only; do
    id=lp-mode-$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')-r1
    default_case "mode-$name" "$id"
    out=$(run_case_spawn "$id" "$PROJ_DIR" --mode "$name" --yolo off --harness claude --no-launch-preset "$REASON"); status=$?
    refused_before_launch "$id" "an opt-out on a $name ship" "refused with --mode $name" "$out" "$status"
    assert_contains "$out" "keep the preset, or pass --mode no-mistakes" "the $name refusal did not name both ways out"
  done

  id=lp-both-r1
  default_case both "$id"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --launch-preset kit --no-launch-preset "$REASON"); status=$?
  refused_before_launch "$id" "an opt-out together with --launch-preset" "contradict each other" "$out" "$status"

  id=lp-codexdef-r1
  default_case codexdef "$id"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness codex); status=$?
  refused_before_launch "$id" "a non-Claude ship of a project with a default" "applies to the claude harness only (got codex)" "$out" "$status"
  assert_contains "$out" "is project $(basename "$PROJ_DIR")'s default" "the refusal did not say the preset came from the project default"
  assert_contains "$out" '--mode no-mistakes --no-launch-preset' "the refusal did not name the opt-out"

  id=lp-scoutopt-r1
  default_case scoutopt "$id"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --scout --harness claude --no-launch-preset "$REASON"); status=$?
  refused_before_launch "$id" "an opt-out on a scout" "applies to ship spawns only" "$out" "$status"

  id=lp-nodefault-r1
  make_case nodefault "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude --no-launch-preset "$REASON"); status=$?
  refused_before_launch "$id" "an opt-out where no default is declared" "has nothing to opt out of" "$out" "$status"

  id=lp-dup-r1
  make_case dup "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" 'other kit' 'other kit'
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude); status=$?
  refused_before_launch "$id" "a ship under a malformed default file" "names project 'other' twice" "$out" "$status"
  pass "project default: an opt-out without a reason, on direct-PR or local-only, with --launch-preset, on a scout, or with no default, a non-Claude ship without an opt-out, and a malformed default file all refuse before launch"
}

test_default_ignores_scouts() {
  local id=lp-scout-a1 out status seen
  make_case scout "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --scout --harness claude)
  status=$?
  expect_code 0 "$status" "a scout of a project with a default should launch"$'\n'"$out"
  assert_no_grep 'launch_preset=' "$HOME_DIR/state/$id.meta" "a scout received the project default"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  assert_no_preset_material "$seen" "a scout of a project with a default"
  pass "project default: a scout never receives it"
}

# --- verdict folder ---------------------------------------------------------

# A preset's verdict_dir is the folder the worker is told to save its verdicts
# in, the folder the task record keeps, and the reason the requirement is
# mandatory: the brief written from the preset and the spawn that resolves it
# must agree, and a spawn without --require-verdict is refused.
test_verdict_dir_reaches_brief_and_record() {
  local id=lp-verdict-a1 out status brief want seen
  make_case verdict "$id"
  write_preset "$HOME_DIR" vk '{"verdict_dir":"~/evidence/{task}/verdicts"}'
  printf '/usr/local/bin/verify-check\n' > "$HOME_DIR/config/verdict-check"
  want="$HOME_DIR/user-home/evidence/$id/verdicts"
  brief="$HOME_DIR/data/$id/brief.md"
  scaffold() {  # <fm-brief flag>...
    rm -f "$brief"
    HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
      "$ROOT/bin/fm-brief.sh" "$id" project --mode direct-PR "$@" >/dev/null || fail "fm-brief $* should scaffold"
    sed -i.bak -e 's/{TASK}/Ship it./' -e 's/{FIRSTMATE_SPEC}/Ship it./' "$brief"
  }

  scaffold
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset vk)
  status=$?
  [ "$status" -ne 0 ] || fail "a spawn on a preset with verdict_dir launched without --require-verdict"$'\n'"$out"
  assert_contains "$out" "launch preset vk declares verdict_dir, so every ship launched with it requires a verdict saved in $want" \
    "the mandatory refusal did not name the preset and its folder"
  assert_contains "$out" "bin/fm-brief.sh --require-verdict --launch-preset vk and spawn with --require-verdict" "the refusal did not give the remedy"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refused spawn still recorded a task"

  scaffold --require-verdict --launch-preset vk
  grep -qxF "Verdict folder: $want" "$brief" || fail "the brief did not name the preset's folder for this task: $(grep '^Verdict folder' "$brief")"
  assert_grep "exists under \`$want/<pr-number>/\`" "$brief" "the brief did not tell the worker to save its verdict in the preset's folder"

  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset vk --require-verdict)
  status=$?
  expect_code 0 "$status" "a --require-verdict spawn on a preset with verdict_dir should launch"$'\n'"$out"
  assert_equals "verdict_dir=$want" "$(grep '^verdict_dir=' "$HOME_DIR/state/$id.meta")" "the task record did not keep the resolved folder"
  grep -qx 'require_verdict=1' "$HOME_DIR/state/$id.meta" || fail "the task record did not keep the requirement"
  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted launch failed to run"$'\n'"$seen"
  arg_after "$seen" --add-dir | grep -qxF "$want" \
    || fail "the worker was not granted the preset's verdict folder: $(arg_after "$seen" --add-dir)"
  pass "verdict_dir: the brief, the task record and the worker's directory grant carry the preset's folder for this task, and the preset makes the requirement mandatory"
}

# A local-only ship on a preset with verdict_dir spawns with the requirement
# and the preset's folder recorded, and a line shaped like the folder line but
# quoted in the task text is not read as the brief's folder.
test_verdict_dir_local_only_spawn() {
  local id=lp-verdict-l1 out status brief want
  make_case verdict-local "$id"
  write_preset "$HOME_DIR" vk '{"verdict_dir":"~/evidence/{task}/verdicts"}'
  printf '/usr/local/bin/verify-check\n' > "$HOME_DIR/config/verdict-check"
  want="$HOME_DIR/user-home/evidence/$id/verdicts"
  brief="$HOME_DIR/data/$id/brief.md"
  rm -f "$brief"
  HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    "$ROOT/bin/fm-brief.sh" "$id" project --mode local-only --require-verdict --launch-preset vk >/dev/null \
    || fail "a local-only --require-verdict --launch-preset brief should scaffold"
  awk '/[{]TASK[}]/ { print "Ship it."; print "Verdict folder: /quoted/example"; next } { gsub(/[{]FIRSTMATE_SPEC[}]/, "Ship it."); print }' \
    "$brief" > "$brief.new" && mv "$brief.new" "$brief"
  assert_grep "exists under \`$want/no-pr/\`" "$brief" "the local-only brief did not name the preset folder's no-PR verdict location"

  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode local-only --yolo off --harness claude --launch-preset vk --require-verdict)
  status=$?
  expect_code 0 "$status" "a local-only --require-verdict spawn on a preset with verdict_dir should launch"$'\n'"$out"
  grep -qx 'mode=local-only' "$HOME_DIR/state/$id.meta" || fail "the task record did not keep the local-only mode"
  grep -qx 'require_verdict=1' "$HOME_DIR/state/$id.meta" || fail "the local-only task record did not keep the requirement"
  assert_equals "verdict_dir=$want" "$(grep '^verdict_dir=' "$HOME_DIR/state/$id.meta")" "the local-only task record did not keep the preset's folder"
  pass "verdict_dir: a local-only ship spawns with the requirement and the preset's folder recorded, and a quoted folder line elsewhere in the brief is ignored"
}

# The project default preset is applied without any preset flag, so a ship of
# a project whose default declares verdict_dir is refused without the
# requirement just the same.
test_verdict_dir_from_the_project_default() {
  local id=lp-verdict-d1 out status
  make_case verdict-default "$id"
  write_preset "$HOME_DIR" vk '{"verdict_dir":"/srv/evidence/{task}/verdicts"}'
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") vk"
  printf '/usr/local/bin/verify-check\n' > "$HOME_DIR/config/verdict-check"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude)
  status=$?
  [ "$status" -ne 0 ] || fail "a ship of a project whose default preset declares verdict_dir launched without --require-verdict"$'\n'"$out"
  assert_contains "$out" "launch preset vk declares verdict_dir, so every ship launched with it requires a verdict saved in /srv/evidence/$id/verdicts" \
    "the project-default refusal did not name the preset and its folder"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refused spawn still recorded a task"
  pass "verdict_dir: a ship given the preset as its project's default is refused without --require-verdict"
}

# A brief written without the preset names the home's default folder, which the
# preset's spawn would not read, so the spawn refuses it with the remedy; a
# preset without verdict_dir keeps the default folder and needs no requirement.
test_verdict_dir_brief_must_match_the_preset() {
  local id=lp-verdict-b1 out status
  make_case verdict-mismatch "$id"
  write_preset "$HOME_DIR" vk '{"verdict_dir":"/srv/evidence/{task}/verdicts"}'
  write_preset "$HOME_DIR" plain '{"args":["--plain-mark"]}'
  printf '/usr/local/bin/verify-check\n' > "$HOME_DIR/config/verdict-check"
  rm -f "$HOME_DIR/data/$id/brief.md"
  FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    "$ROOT/bin/fm-brief.sh" "$id" project --mode direct-PR --require-verdict >/dev/null || fail "a default-folder brief should scaffold"
  sed -i.bak -e 's/{TASK}/Ship it./' -e 's/{FIRSTMATE_SPEC}/Ship it./' "$HOME_DIR/data/$id/brief.md"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset vk --require-verdict)
  status=$?
  [ "$status" -ne 0 ] || fail "a spawn whose brief names the default folder launched on a preset with verdict_dir"$'\n'"$out"
  assert_contains "$out" "the brief's verdict section names $HOME_DIR/data/$id/verdicts but this spawn's verdict check reads /srv/evidence/$id/verdicts (launch preset vk's verdict_dir)" \
    "the mismatch refusal did not name both folders"
  assert_contains "$out" "re-scaffold the brief with bin/fm-brief.sh --require-verdict --launch-preset vk" "the mismatch refusal did not give the remedy"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the mismatched spawn still recorded a task"

  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset plain --require-verdict)
  status=$?
  expect_code 0 "$status" "a preset without verdict_dir should keep the default folder"$'\n'"$out"
  assert_equals "verdict_dir=$HOME_DIR/data/$id/verdicts" "$(grep '^verdict_dir=' "$HOME_DIR/state/$id.meta")" \
    "a preset without verdict_dir did not record the default folder"

  write_preset "$HOME_DIR" empty '{"verdict_dir":""}'
  out=$(run_case_spawn lp-verdict-b2 "$PROJ_DIR" --mode direct-PR --yolo off --harness claude --launch-preset empty)
  status=$?
  [ "$status" -ne 0 ] || fail "a preset with an empty verdict_dir launched"$'\n'"$out"
  assert_contains "$out" "verdict_dir must be a string that starts with '/' or '~/' and holds {task}" "an empty verdict_dir was not refused as malformed"
  pass "verdict_dir: the spawn refuses a brief naming another folder than the preset's, an empty verdict_dir is refused, and a preset without the key keeps the default"
}

# --- relaunch ---------------------------------------------------------------
#
# bin/fm-control.sh relaunch stops the agent and rebuilds the launch through
# bin/fm-spawn.sh --relaunch. The stub models just enough pane lifecycle for
# that transaction: the exit command leaves a bare shell, and a launch literal
# starts the harness named in `becomes`.
make_relaunch_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || { payload=$(cat "$staged"); printf '%s\n' "$payload" > "$D/launch"; }
          ;;
      esac
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command" ;;
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*) cat "$D/becomes" > "$D/command" ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
}

# make_relaunch_case <name> <id>: a running claude ship task recorded with the
# kit preset. Sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR.
make_relaunch_case() {
  local name=$1 id=$2
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/proj"
  WT_DIR="$CASE_DIR/wt"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects" \
    "$CASE_DIR/fake" "$CASE_DIR/user-home"
  touch "$HOME_DIR/state/.last-watcher-beat"
  make_relaunch_stub "$CASE_DIR"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  printf 'claude' > "$CASE_DIR/fake/command"
  printf 'claude' > "$CASE_DIR/fake/becomes"
  printf '%s\n' "fm-$id" > "$CASE_DIR/fake/windows"
  printf '%s' "$WT_DIR" > "$CASE_DIR/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$WT_DIR"
    echo "project=$PROJ_DIR"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$CASE_DIR/tasktmp"
    echo "model=default"
    echo "effort=default"
    echo "launch_preset=kit"
  } > "$HOME_DIR/state/$id.meta"
}

run_relaunch() {  # <id> <args...>
  local id=$1
  shift
  env PATH="$CASE_DIR/fakebin:$PATH" FM_HOME="$HOME_DIR" FM_FAKE_DIR="$CASE_DIR/fake" \
    HOME="$CASE_DIR/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$CONTROL" "$id" relaunch --note 'replacement continues the same task' "$@" 2>&1
}

test_gateway_launch_keeps_one_merged_settings() {
  local id=lp-gateway-a1 out status seen settings
  make_case gateway "$id"
  write_kit_preset "$HOME_DIR" "$CASE_DIR/preset-settings"
  # The gateway's shared settings file, which also names the preset's "note".
  mkdir -p "$HOME_DIR/user-home/.claude"
  printf '%s\n' '{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:8317"},"apiKeyHelper":"cat key","note":"gateway"}' \
    > "$HOME_DIR/user-home/.claude/cliproxy-settings.json"
  out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --harness claude \
    --model gpt-6-sol --gateway cliproxy --launch-preset kit)
  status=$?
  expect_code 0 "$status" "a gateway spawn with a launch preset should launch"$'\n'"$out"

  seen=$(run_launch "$FAKEBIN_DIR" "$(cat "$LAUNCH_LOG")") || fail "the emitted gateway launch failed to run"$'\n'"$seen"
  assert_equals "$ODD_DIR" "$(arg_after "$seen" --plugin-dir)" "the gateway launch lost the preset argument"
  assert_equals 1 "$(arg_count "$seen" --settings)" "a gateway launch with a preset must still pass exactly one --settings"
  settings=$(arg_after "$seen" --settings)
  printf '%s' "$settings" | jq -e '
    .hooks == {"Stop": []}
    and .note == "gateway"
    and .feedbackDrafts == "off"
    and .env.ANTHROPIC_BASE_URL == "http://127.0.0.1:8317"
    and .apiKeyHelper == "cat key"
  ' >/dev/null || fail "the one --settings must hold the preset settings beneath the gateway's and firstmate's, got: $settings"
  pass "gateway: the preset's settings merge beneath the gateway and worker settings in the one --settings"
}

test_relaunch_keeps_the_preset() {
  local id=lp-relaunch-a1 out status seen
  make_relaunch_case relaunch "$id"
  out=$(run_relaunch "$id")
  status=$?
  expect_code 0 "$status" "a relaunch of a preset task should succeed"$'\n'"$out"
  assert_equals 1 "$(grep -cx 'launch_preset=kit' "$HOME_DIR/state/$id.meta")" \
    "the relaunched task record should keep the preset exactly once"
  seen=$(run_launch "$CASE_DIR/fakebin" "$(cat "$CASE_DIR/fake/launch")") \
    || fail "the replacement launch failed to run"$'\n'"$seen"
  assert_equals "$ODD_DIR" "$(arg_after "$seen" --plugin-dir)" "the replacement lost the preset's arguments"
  assert_contains "$seen" "env:PRESET_MARK=$ODD" "the replacement lost the preset's environment"
  assert_equals '[]' "$(arg_after "$seen" --settings | jq -c '.hooks.Stop')" "the replacement lost the preset's settings"
  pass "relaunch: the replacement agent keeps the recorded preset's arguments, environment, and settings"
}

test_relaunch_harness_change_drops_the_preset() {
  local id=lp-switch-a1 out status launch
  make_relaunch_case switch "$id"
  printf 'codex' > "$CASE_DIR/fake/becomes"
  out=$(run_relaunch "$id" --harness codex)
  status=$?
  expect_code 0 "$status" "a relaunch onto codex should succeed"$'\n'"$out"
  assert_no_grep 'launch_preset=' "$HOME_DIR/state/$id.meta" "a Claude preset followed the task onto another harness"
  launch=$(cat "$CASE_DIR/fake/launch")
  assert_not_contains "$launch" '--plugin-dir' "the codex replacement carried the Claude preset's arguments"
  assert_not_contains "$launch" 'PRESET_MARK' "the codex replacement carried the Claude preset's environment"
  pass "relaunch onto another harness: the Claude preset is dropped from the launch and the task record"
}

test_relaunch_refuses_a_claude_wrapper_without_config_dir() {
  local id=lp-relwrap-a1 out status
  make_relaunch_case relwrap "$id"
  install_claude_wrapper "$CASE_DIR/wrapper-bin"
  write_preset "$HOME_DIR" kit "$(jq -n --arg d "$CASE_DIR/wrapper-bin" '{path_prepend: [$d]}')"
  out=$(run_relaunch "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a relaunch whose recorded preset now carries a claude wrapper without a config directory still ran"$'\n'"$out"
  assert_contains "$out" "declares no claude_config_dir" "the relaunch refusal did not name the missing config directory"
  assert_equals claude "$(cat "$CASE_DIR/fake/command")" "the running agent was stopped for a relaunch that had to be refused"
  [ ! -e "$CASE_DIR/fake/launch" ] || fail "a refused relaunch still sent a launch command"
  pass "relaunch: a recorded preset whose PATH carries a claude wrapper without claude_config_dir refuses before the running agent is stopped"
}

test_relaunch_keeps_the_opt_out() {
  local id=lp-keepout-a1 out status launch
  make_relaunch_case keepout "$id"
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  sed -i -e '/^launch_preset=/d' "$HOME_DIR/state/$id.meta"
  printf 'no_launch_preset=%s\n' "$REASON" >> "$HOME_DIR/state/$id.meta"
  out=$(run_relaunch "$id")
  status=$?
  expect_code 0 "$status" "a relaunch of an opted-out ship should succeed"$'\n'"$out"
  assert_equals "no_launch_preset=$REASON" "$(grep '^no_launch_preset=' "$HOME_DIR/state/$id.meta")" \
    "the relaunched record should keep the opt-out reason exactly once"
  assert_no_regex '^launch_preset=' "$HOME_DIR/state/$id.meta" "a relaunch applied the project default to an opted-out ship"
  launch=$(cat "$CASE_DIR/fake/launch")
  assert_not_contains "$launch" '--plugin-dir' "the replacement of an opted-out ship carried the default preset"
  pass "relaunch: an opted-out ship stays opted out, with its reason, though its project declares a default"
}

test_relaunch_refuses_dropping_a_default_project_preset() {
  local id=lp-dropdef-a1 out status
  make_relaunch_case dropdef "$id"
  write_project_default "$HOME_DIR" "$(basename "$PROJ_DIR") kit"
  sed -i -e 's/^mode=no-mistakes$/mode=direct-PR/' "$HOME_DIR/state/$id.meta"
  printf 'codex' > "$CASE_DIR/fake/becomes"
  out=$(run_relaunch "$id" --harness codex)
  status=$?
  [ "$status" -ne 0 ] || fail "a relaunch dropping a default project's preset from a direct-PR ship still ran"$'\n'"$out"
  assert_contains "$out" "would drop launch preset kit" "the relaunch refusal did not name the dropped preset"
  assert_equals claude "$(cat "$CASE_DIR/fake/command")" "the running agent was stopped for a relaunch that had to be refused"
  [ ! -e "$CASE_DIR/fake/launch" ] || fail "a refused relaunch still sent a launch command"
  assert_equals 1 "$(grep -cx 'launch_preset=kit' "$HOME_DIR/state/$id.meta")" "a refused relaunch changed the task record"
  pass "relaunch: moving a direct-PR ship of a project with a default off claude refuses before the running agent is stopped"
}

# A relaunch keeps the folder the worker was told even after the preset's
# verdict_dir changes, and a task spawned before the preset declared one keeps
# relaunching without the requirement it never had.
test_relaunch_keeps_the_verdict_folder() {
  local id=lp-verdict-r1 out status old
  make_relaunch_case verdict-relaunch "$id"
  old="$CASE_DIR/old/$id/verdicts"
  printf 'require_verdict=1\nverdict_dir=%s\n' "$old" >> "$HOME_DIR/state/$id.meta"
  printf '\n# Independent verdict\nVerdict requirement: required\nVerdict folder: %s\n' "$old" >> "$HOME_DIR/data/$id/brief.md"
  write_preset "$HOME_DIR" kit "{\"verdict_dir\":\"$CASE_DIR/new/{task}/verdicts\"}"
  out=$(run_relaunch "$id")
  status=$?
  expect_code 0 "$status" "a relaunch of a verdict task should succeed"$'\n'"$out"
  assert_equals "verdict_dir=$old" "$(grep '^verdict_dir=' "$HOME_DIR/state/$id.meta")" \
    "the relaunch did not keep the recorded folder exactly once"

  id=lp-verdict-r3
  make_relaunch_case verdict-relaunch-moved "$id"
  old="$CASE_DIR/old/$id/verdicts"
  printf 'require_verdict=1\nverdict_dir=%s\n' "$old" >> "$HOME_DIR/state/$id.meta"
  printf '\n# Independent verdict\nVerdict requirement: required\nVerdict folder: %s\n' "$CASE_DIR/new/$id/verdicts" >> "$HOME_DIR/data/$id/brief.md"
  out=$(run_relaunch "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a relaunch whose brief names a folder other than the recorded one was accepted"$'\n'"$out"
  assert_contains "$out" "verdict folder mismatch for $id: the brief's verdict section names $CASE_DIR/new/$id/verdicts but this spawn's verdict check reads $old (the folder recorded when $id was spawned); restore the brief's Verdict folder line to $old" \
    "the relaunch folder mismatch was not refused with both folders and the remedy"
  assert_equals claude "$(cat "$CASE_DIR/fake/command")" "the running agent was stopped for a relaunch that had to be refused"
  assert_equals "verdict_dir=$old" "$(grep '^verdict_dir=' "$HOME_DIR/state/$id.meta")" "the refused relaunch changed the recorded folder"

  id=lp-verdict-r2
  make_relaunch_case verdict-legacy "$id"
  write_preset "$HOME_DIR" kit "{\"verdict_dir\":\"$CASE_DIR/new/{task}/verdicts\"}"
  out=$(run_relaunch "$id")
  status=$?
  expect_code 0 "$status" "a relaunch of a task spawned before its preset declared verdict_dir should succeed"$'\n'"$out"
  assert_no_regex '^(require_verdict|verdict_dir)=' "$HOME_DIR/state/$id.meta" "a relaunch added a verdict requirement the task never had"
  pass "relaunch: the recorded verdict folder is kept unchanged, a brief naming another folder is refused before the running agent stops, and an older task is not newly gated by its preset"
}

test_relaunch_refuses_a_broken_preset_before_stopping() {
  local id=lp-broken-a1 out status
  make_relaunch_case broken "$id"
  rm -f "$HOME_DIR/config/launch-presets/kit.json"
  out=$(run_relaunch "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "a relaunch whose recorded preset is gone still ran"$'\n'"$out"
  assert_contains "$out" "unknown launch preset 'kit'" "the relaunch refusal did not name the missing preset"
  assert_equals claude "$(cat "$CASE_DIR/fake/command")" "the running agent was stopped for a relaunch that had to be refused"
  [ ! -e "$CASE_DIR/fake/launch" ] || fail "a refused relaunch still sent a launch command"
  assert_grep 'launch_preset=kit' "$HOME_DIR/state/$id.meta" "a refused relaunch changed the task record"
  pass "relaunch: a recorded preset that no longer checks out refuses before the running agent is stopped"
}

test_spawn_carries_the_preset
test_permission_mode_and_default_model
test_refusals_before_launch
test_claude_wrapper_law
test_declared_config_dir_gets_the_trust_and_the_launch
test_declared_config_dir_with_a_worker_account
test_no_flag_launch_is_unchanged
test_project_default_applied
test_explicit_preset_wins_over_default
test_opt_out_with_reason_on_no_mistakes
test_non_claude_ship_opts_out_on_no_mistakes
test_default_refusals_before_launch
test_default_ignores_scouts
test_verdict_dir_reaches_brief_and_record
test_verdict_dir_local_only_spawn
test_verdict_dir_brief_must_match_the_preset
test_verdict_dir_from_the_project_default
test_gateway_launch_keeps_one_merged_settings
test_relaunch_keeps_the_preset
test_relaunch_harness_change_drops_the_preset
test_relaunch_refuses_a_broken_preset_before_stopping
test_relaunch_refuses_a_claude_wrapper_without_config_dir
test_relaunch_keeps_the_opt_out
test_relaunch_refuses_dropping_a_default_project_preset
test_relaunch_keeps_the_verdict_folder

echo "# all fm-spawn-launch-preset tests passed"
