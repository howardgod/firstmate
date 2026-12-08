#!/usr/bin/env bash
# Local-only landing must use the durable done head, including across races.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-local)
fm_git_identity fmtest fmtest@example.invalid

make_case() {
  local name=$1
  CASE="$TMP_ROOT/$name"
  PROJ="$CASE/project"
  WT="$CASE/worker"
  HOME_DIR="$CASE/home"
  META="$HOME_DIR/state/local-task.meta"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$HOME_DIR/bin/fm-guard.sh"
  chmod +x "$HOME_DIR/bin/fm-guard.sh"
  fm_git_worktree "$PROJ" "$WT" fm/local-task
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m X
  X=$(git -C "$WT" rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' \
    "$PROJ" "$WT" > "$META"
}

record_done() {
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    'done [at=1790000000]: ready in branch fm/local-task' \
    "$HOME_DIR/state" local-task "$META"
}

land() {
  local task=local-task
  [ "$#" -eq 0 ] || task=$1
  FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "${MERGE_SCRIPT:-$ROOT/bin/fm-merge-local.sh}" "$task"
}

assert_refused() {
  local out rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "landing unexpectedly succeeded: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'refusal left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'refusal left approved files behind'
}

test_branch_advance_does_not_change_approval() {
  make_case advanced
  record_done || fail 'done head was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  assert_refused
  # Re-reading the old done report must not silently approve Y.
  record_done >/dev/null 2>&1 && fail 'stale done report was rebound to Y'
  git -C "$WT" reset -q --hard "$X"
  land >/dev/null || fail 'approved X did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'landing left a dirty checkout'
  pass 'branch advance refuses, and restoring the reported X lands exactly X'
}

test_missing_and_malformed_head_refuse() {
  local value
  for value in missing empty abbreviated expression duplicate; do
    make_case "$value"
    case "$value" in
      missing) ;;
      empty) printf 'local_done_head=\n' >> "$META" ;;
      abbreviated) printf 'local_done_head=%s\n' "${X:0:8}" >> "$META" ;;
      expression) printf 'local_done_head=refs/heads/fm/local-task\n' >> "$META" ;;
      duplicate) printf 'local_done_head=%s\nlocal_done_head=%s\n' "$X" "$X" >> "$META" ;;
    esac
    assert_refused
  done
  pass 'missing, malformed and ambiguous done heads refuse without moving main'
}

# A Git shim moves the branch inside the final ref-changing Git invocation.
# It is a scheduling seam only: every Git operation still uses the real binary.
test_change_after_hold_check_refuses() {
  local real_git out rc
  real_git=$(command -v git)
  make_case race-branch
  record_done || fail 'race fixture done was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  Y=$(git -C "$WT" rev-parse HEAD)
  git -C "$WT" reset -q --hard "$X"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *' merge --ff-only '*|*' update-ref '*' --stdin')
    "$REAL_GIT" -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y" || exit $?
    printf 'moved\n' > "$RACE_MARKER"
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$CASE/fakebin/git"
  rc=0
  out=$(PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" RACE_MARKER="$CASE/moved" \
    RACE_PROJ="$PROJ" RACE_Y="$Y" land 2>&1) || rc=$?
  [ -f "$CASE/moved" ] || fail 'branch race was not exercised'
  [ "$(git -C "$PROJ" rev-parse refs/heads/fm/local-task)" = "$Y" ] || fail 'worker branch did not move'
  [ "$rc" -ne 0 ] || fail "branch race unexpectedly landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'branch race moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'branch race left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'branch race left approved files behind'
  pass 'a branch move inside the final Git invocation refuses without changing main or its checkout'
}

test_diverged_default_refuses() {
  make_case diverged
  record_done || fail 'diverged fixture done was not accepted'
  git -C "$PROJ" commit -q --allow-empty -m diverged
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  assert_refused
  pass 'a diverged default branch refuses without changing main or its checkout'
}

test_change_during_approval_check_refuses() {
  local mode out rc
  for mode in branch approval; do
    make_case "approval-$mode"
    record_done || fail 'approval race fixture done was not accepted'
    git -C "$WT" commit -q --allow-empty -m Y
    Y=$(git -C "$WT" rev-parse HEAD)
    git -C "$WT" reset -q --hard "$X"
    cp -R "$ROOT/bin" "$CASE/toolbin"
    cat > "$CASE/toolbin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_MODE" = branch ]; then
  git -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y"
else
  printf 'local_done_head=%s\n' "$RACE_Y" >> "$RACE_META"
fi
exit 3
SH
    rc=0
    out=$(MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" RACE_MODE="$mode" \
      RACE_PROJ="$PROJ" RACE_Y="$Y" RACE_META="$META" land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "approval race succeeded: $out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'approval race moved main'
  done
  pass 'approval and branch changes during the hold read refuse without moving main'
}

test_snapshot_cannot_pin_a_replacement_task() {
  local captured
  make_case stale-snapshot
  captured="$CASE/local-task.meta"
  cp "$META" "$captured"
  printf 'spawn_gen=replacement\n' >> "$META"
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    'done: ready' "$HOME_DIR/state" local-task "$captured" >/dev/null 2>&1 \
    && fail 'a stale snapshot pinned a replacement task'
  assert_no_regex '^local_done_head=' "$META" 'stale snapshot changed live readiness'
  pass 'captured metadata cannot pin a replacement task generation'
}

test_done_recording_preserves_caller_locks() {
  local caller
  for caller in ledger teardown; do
    make_case "locked-$caller"
    (
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      local lock control='' owner
      lock=$(fm_meta_lock_path "$META") || exit 1
      if [ "$caller" = teardown ]; then
        control="$HOME_DIR/state/.control-local-task.lock"
        fm_lock_try_acquire "$control" || exit 1
      fi
      fm_lock_try_acquire "$lock" || exit 1
      fm_current_pid owner || exit 1
      trap 'fm_lock_release "$lock"; [ -z "$control" ] || fm_lock_release "$control"' EXIT
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready again' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      git -C "$WT" commit -q --allow-empty -m Y || exit 1
      if FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: changed' "$HOME_DIR/state" local-task "$META" meta-locked >/dev/null; then
        exit 1
      fi
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      [ "$(cat "$lock/pid")" = "$owner" ] || exit 1
      [ -z "$control" ] || [ "$(cat "$control/pid")" = "$owner" ] || exit 1
    ) || fail "$caller: done recording failed or changed the caller's locks"
  done
  pass 'ledger and teardown record the first done head without reacquiring or releasing caller locks'
}

test_two_tasks_cannot_undo_a_same_tree_landing() {
  local real_git real_sleep other first_pid second_pid first_rc=0 second_rc=0 i project_lock
  make_case same-tree
  record_done || fail 'first task readiness was not accepted'
  other=$(printf 'second task\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$BASE")
  git -C "$PROJ" update-ref refs/heads/fm/other-task "$other"
  printf 'kind=ship\nmode=local-only\nbranch=fm/other-task\nproject=%s\nspawn_gen=fixture-2\nlocal_done_head=%s\n' \
    "$PROJ" "$other" > "$HOME_DIR/state/other-task.meta"
  [ "$other" != "$X" ] || fail 'same-tree commits were not distinct'
  [ "$(git -C "$PROJ" rev-parse "$other^{tree}")" = "$(git -C "$PROJ" rev-parse "$X^{tree}")" ] \
    || fail 'the two approved commits have different trees'
  real_git=$(command -v git)
  real_sleep=$(command -v sleep)
  project_lock="$(git -C "$PROJ" rev-parse --absolute-git-dir)/fm-local-landing.lock"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
wait_for() {
  local i=0
  while [ ! -f "$RACE_DIR/$1" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$RACE_DIR/$1" ]
}
case "$*" in
  *' read-tree -m -u '*)
    if [ ! -f "$RACE_DIR/$RACE_ROLE.staged" ]; then
      : > "$RACE_DIR/$RACE_ROLE.ready"
      if [ "$RACE_ROLE" = first ]; then
        wait_for release-first || exit 90
      else
        wait_for first.staged || exit 91
      fi
      "$REAL_GIT" "$@" || exit $?
      : > "$RACE_DIR/$RACE_ROLE.staged"
      exit 0
    fi
    ;;
  *' update-ref '*' --stdin')
    if [ "$RACE_ROLE" = first ]; then
      if [ -f "$RACE_DIR/second.ready" ]; then
        wait_for second.staged || exit 92
      fi
    else
      wait_for first.updated || exit 93
    fi
    "$REAL_GIT" "$@" || exit $?
    : > "$RACE_DIR/$RACE_ROLE.updated"
    exit 0
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  cat > "$CASE/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_ROLE" = second ] && [ -d "$RACE_PROJECT_LOCK" ] \
  && [ -d "$RACE_CONTROL_LOCK" ] && [ ! -f "$RACE_DIR/second.ready" ]; then
  : > "$RACE_DIR/second.waiting"
fi
exec "$REAL_SLEEP" "$@"
SH
  chmod +x "$CASE/fakebin/git" "$CASE/fakebin/sleep"
  (
    first_pid='' second_pid=''
    trap ': > "$CASE/release-first"; [ -z "$first_pid" ] || { kill "$first_pid" 2>/dev/null || true; wait "$first_pid" 2>/dev/null || true; }; [ -z "$second_pid" ] || { kill "$second_pid" 2>/dev/null || true; wait "$second_pid" 2>/dev/null || true; }' EXIT
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=first \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land > "$CASE/first.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    first_pid=$!
    i=0
    while [ ! -f "$CASE/first.ready" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
    [ -f "$CASE/first.ready" ] || fail 'first landing never reached its checkout update'
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=second \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land other-task > "$CASE/second.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    second_pid=$!
    i=0
    while [ "$i" -lt 300 ]; do
      [ ! -f "$CASE/second.ready" ] || break
      if [ -f "$CASE/second.waiting" ]; then
        [ -d "$project_lock" ] || fail 'the contended project lock disappeared'
        kill -0 "$second_pid" 2>/dev/null || fail 'second landing exited before contending'
        break
      fi
      sleep 0.1
      i=$((i + 1))
    done
    [ "$i" -lt 300 ] || fail 'second landing neither prepared nor contended for the checkout'
    : > "$CASE/release-first"
    wait "$first_pid" || first_rc=$?
    wait "$second_pid" || second_rc=$?
    first_pid='' second_pid=''
    [ "$first_rc" -eq 0 ] || fail "first landing failed: $(cat "$CASE/first.out")"
    [ "$second_rc" -ne 0 ] || fail "second landing unexpectedly succeeded: $(cat "$CASE/second.out")"
    [ -f "$CASE/first.updated" ] || fail 'the first ref transaction did not run'
    if [ -f "$CASE/second.ready" ]; then
      [ -f "$CASE/second.staged" ] || fail 'the competing checkout was never staged'
    fi
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the competing task moved the landed head'
    [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'the competing task reverted the landed files'
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'the competing task dirtied the landed checkout'
  ) || fail 'two-task same-tree landing corrupted the first result'
  pass 'two approved tasks with the same tree cannot roll back a successful landing'
}

# A local-only task spawned with --require-verdict: its accepted ready head
# reads pending until bin/fm-verdict-check.sh passes for it, the configured
# check receives the no-PR argument shape, a refusal keeps the check's reason,
# and landing needs a pass for that exact head.
test_verdict_required_landing() {
  local out rc reason
  make_case verdict
  printf 'require_verdict=1\n' >> "$META"
  cat > "$CASE/verdict-check" <<SH
#!/bin/sh
printf '%s\\n' "\$*" >> "$CASE/verdict.log"
code=\$(cat "$CASE/verdict-exit")
[ "\$code" = 0 ] || echo 'no verdict for current patch' >&2
exit "\$code"
SH
  chmod +x "$CASE/verdict-check"
  printf '%s\n' "$CASE/verdict-check" > "$HOME_DIR/config/verdict-check"
  verdict_check() {
    FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" bash "$ROOT/bin/fm-verdict-check.sh" local-task
  }

  out=$(verdict_check 2>&1) && fail "a verdict check ran before the done report was accepted: $out"
  case "$out" in *'has no accepted ready head yet'*) ;; *) fail "the early check did not say the head is not yet accepted: $out" ;; esac
  record_done || fail 'done head was not accepted'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) || fail 'an unchecked ready head did not read pending'
  [ "$reason" = 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' ] \
    || fail "the pending reason did not name the command to run: $reason"
  assert_refused
  out=$(land 2>&1) || true
  case "$out" in *"requires a verdict, and no verdict check has passed for its ready head $X"*) ;; *) fail "the landing refusal did not name the missing verdict: $out" ;; esac

  printf '3\n' > "$CASE/verdict-exit"
  rc=0
  out=$(verdict_check 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failing verdict check passed: $out"
  [ "$out" = "error: verdict check refused fm/local-task@$X: no verdict for current patch" ] \
    || fail "the refusal did not lead with the check's reason: $out"
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) || fail 'a refused ready head did not read pending'
  [ "$reason" = "verdict check refused fm/local-task@$X: no verdict for current patch" ] \
    || fail "the pending reading did not carry the refusal: $reason"
  assert_refused

  printf '0\n' > "$CASE/verdict-exit"
  out=$(verdict_check 2>&1) || fail "a passing verdict check refused: $out"
  [ "$(tail -1 "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $BASE $X" ] \
    || fail "the check was not called with the worktree, no-pr, the task's verdict folder, the base and the head: $(tail -1 "$CASE/verdict.log")"
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a passed ready head still read pending'
  land >/dev/null || fail 'a verdict-passed head did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use the verdict-passed head'
  pass 'a verdict-required local-only head reads pending until the check passes, keeps a refusal reason, and lands only after a pass'
}

# A verdict pass covers its head on the base it was checked against: once the
# branch it lands on moves, even to an ancestor of the head, the pass no
# longer lets it land until the check runs again, and a rerun that cannot
# resolve the base discards the earlier pass rather than leaving it standing.
test_verdict_pass_is_tied_to_its_base() {
  local out reason default y
  make_case verdict-base
  printf 'require_verdict=1\n' >> "$META"
  cat > "$CASE/verdict-check" <<SH
#!/bin/sh
printf '%s\\n' "\$*" >> "$CASE/verdict.log"
SH
  chmod +x "$CASE/verdict-check"
  printf '%s\n' "$CASE/verdict-check" > "$HOME_DIR/config/verdict-check"
  verdict_check() {
    FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" bash "$ROOT/bin/fm-verdict-check.sh" local-task
  }
  printf 'approved Y\n' > "$WT/approved.txt"
  git -C "$WT" commit -q -am Y
  y=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'done head was not accepted'
  out=$(verdict_check 2>&1) || fail "a passing verdict check refused: $out"
  [ "$(tail -1 "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $BASE $y" ] \
    || fail "the first check did not run on the original base: $(tail -1 "$CASE/verdict.log")"

  default=$(git -C "$PROJ" symbolic-ref --short HEAD)
  git -C "$PROJ" merge -q --ff-only "$X"
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'a pass made on the old base still read as passed after the base moved'
  [ "$reason" = 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' ] \
    || fail "the moved-base reading did not name the command to run: $reason"
  out=$(land 2>&1) && fail "a head landed on a base its verdict check never saw: $out"
  case "$out" in *"no verdict check has passed for its ready head $y on the current $default tip $X"*) ;; *) fail "the moved-base refusal did not name the head and the new base: $out" ;; esac
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the moved-base refusal moved the branch'

  git -C "$PROJ" branch -q -m "$default" trunk-renamed
  out=$(verdict_check 2>&1) && fail "a check with no resolvable base passed: $out"
  case "$out" in *'cannot be resolved for the verdict check'*) ;; *) fail "the unresolvable-base refusal did not say why: $out" ;; esac
  git -C "$PROJ" branch -q -m trunk-renamed "$default"
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'an earlier pass stood after a rerun was refused'
  case "$reason" in 'verdict check refused '*'cannot be resolved for the verdict check') ;; *) fail "the pending reading did not carry the refused rerun: $reason" ;; esac
  out=$(land 2>&1) && fail "a head landed after its rerun was refused: $out"

  out=$(verdict_check 2>&1) || fail "a passing rerun refused: $out"
  [ "$(tail -1 "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $X $y" ] \
    || fail "the rerun did not check the head against the moved base: $(tail -1 "$CASE/verdict.log")"
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a head rechecked on the current base still read pending'
  land >/dev/null || fail 'a head rechecked on the current base did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$y" ] || fail 'landing did not use the rechecked head'
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a landed head read as needing another verdict check'
  pass 'a verdict pass lets a local-only head land only on the base it was checked against, a refused rerun discards it, and a landed head stays passed'
}

# A verdict check waits for the task's control lock, which a landing holds
# from reading the pass to moving the branch, so a rerun never replaces a
# pass while a landing is acting on it.
test_verdict_check_waits_for_the_control_lock() {
  local pid holder i lock
  make_case verdict-lock
  printf 'require_verdict=1\n' >> "$META"
  printf '#!/bin/sh\nprintf ran >> "%s"\n' "$CASE/verdict.log" > "$CASE/verdict-check"
  chmod +x "$CASE/verdict-check"
  printf '%s\n' "$CASE/verdict-check" > "$HOME_DIR/config/verdict-check"
  record_done || fail 'done head was not accepted'
  lock="$HOME_DIR/state/.control-local-task.lock"
  bash -c '. "$1/bin/fm-wake-lib.sh" && fm_lock_acquire_wait "$2" && : > "$3" && exec sleep 60' _ "$ROOT" "$lock" "$CASE/held" &
  holder=$!
  for i in $(seq 1 100); do
    [ ! -e "$CASE/held" ] || break
    sleep 0.1
  done
  [ -e "$CASE/held" ] || fail 'the stand-in landing never took the control lock'
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" bash "$ROOT/bin/fm-verdict-check.sh" local-task > "$CASE/check.out" 2>&1 &
  pid=$!
  sleep 1
  [ ! -e "$CASE/verdict.log" ] || fail 'the verdict check ran while another holder had the control lock'
  [ ! -e "$HOME_DIR/state/local-task.verdict-passed" ] || fail 'a pass was recorded while another holder had the control lock'
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  for i in $(seq 1 100); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  wait "$pid" || fail "the verdict check failed after the lock was released: $(cat "$CASE/check.out")"
  [ -e "$CASE/verdict.log" ] || fail 'the verdict check did not run once the lock was released'
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'the pass made after the lock was released did not count'
  pass 'a verdict check waits for the task control lock a landing holds'
}

# A local-only task without the requirement is never checked: the command
# refuses, and its landing is unchanged.
test_unflagged_task_has_no_verdict_gate() {
  local out
  make_case verdict-unflagged
  record_done || fail 'done head was not accepted'
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" bash "$ROOT/bin/fm-verdict-check.sh" local-task 2>&1) \
    && fail "an unflagged task ran a verdict check: $out"
  case "$out" in *'was not spawned with --require-verdict'*) ;; *) fail "the refusal did not say why: $out" ;; esac
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'an unflagged ready head read pending'
  land >/dev/null || fail 'an unflagged task did not land'
  pass 'a local-only task without the requirement has no verdict gate'
}

fm_test_run test_two_tasks_cannot_undo_a_same_tree_landing test_branch_advance_does_not_change_approval \
  test_missing_and_malformed_head_refuse test_change_after_hold_check_refuses \
  test_diverged_default_refuses test_change_during_approval_check_refuses \
  test_snapshot_cannot_pin_a_replacement_task test_done_recording_preserves_caller_locks \
  test_verdict_required_landing test_verdict_pass_is_tied_to_its_base \
  test_verdict_check_waits_for_the_control_lock test_unflagged_task_has_no_verdict_gate
