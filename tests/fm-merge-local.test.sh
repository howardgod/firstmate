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
      # shellcheck disable=SC2030 # The fixture environment stays inside this isolated subshell.
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      # shellcheck disable=SC2030 # The fixture control lock is subshell-local by design.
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

test_control_locked_done_recording_takes_metadata_lock() {
  (
    local holder i control lock
    make_case control-locked
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
    (
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      lock=$(fm_meta_lock_path "$META") || exit 1
      fm_lock_try_acquire "$lock" || exit 1
      trap 'fm_lock_release "$lock"' EXIT
      : > "$CASE/meta-held"
      i=0
      while [ ! -e "$CASE/release-meta" ] && [ "$i" -lt 600 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      [ -e "$CASE/release-meta" ] || exit 1
      fm_lock_release "$lock" || exit 1
      : > "$CASE/meta-released"
    ) &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    holder=$!
    # shellcheck disable=SC2031 # The cleanup releases the control lock this shell acquired.
    trap 'kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; [ -z "$control" ] || fm_lock_release "$control" || true' EXIT
    i=0
    while [ ! -e "$CASE/meta-held" ] && [ "$i" -lt 600 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    [ -e "$CASE/meta-held" ] || exit 1
    control="$HOME_DIR/state/.control-local-task.lock"
    fm_lock_try_acquire "$control" || exit 1
    FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
      'done: ready' "$HOME_DIR/state" local-task "$META" control-locked >/dev/null 2>&1 && exit 1
    assert_no_regex '^local_done_head=' "$META" 'the pin published while another process held the metadata lock'
    : > "$CASE/release-meta"
    wait "$holder" || exit 1
    holder=''
    [ -e "$CASE/meta-released" ] || exit 1
    FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
      'done: ready' "$HOME_DIR/state" local-task "$META" control-locked || exit 1
    [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
    [ "$(grep -c '^local_done_head=' "$META")" = 1 ] || exit 1
    fm_lock_release "$control" || exit 1
    control=''
    trap - EXIT
  ) || fail 'control-locked done recording did not take and honour the metadata lock'
  pass 'control-locked done recording skips only the control lock and publishes the head once'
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
# and the landing runs the check again itself and lands only on a pass.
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
  printf '3\n' > "$CASE/verdict-exit"

  out=$(verdict_check 2>&1) && fail "a verdict check ran before the done report was accepted: $out"
  case "$out" in *'has no accepted ready head yet'*) ;; *) fail "the early check did not say the head is not yet accepted: $out" ;; esac
  record_done || fail 'done head was not accepted'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) || fail 'an unchecked ready head did not read pending'
  [ "$reason" = 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' ] \
    || fail "the pending reason did not name the command to run: $reason"

  rc=0
  out=$(verdict_check 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failing verdict check passed: $out"
  [ "$out" = "error: verdict check refused fm/local-task@$X: no verdict for current patch" ] \
    || fail "the refusal did not lead with the check's reason: $out"
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) || fail 'a refused ready head did not read pending'
  [ "$reason" = "verdict check refused fm/local-task@$X: no verdict for current patch" ] \
    || fail "the pending reading did not carry the refusal: $reason"
  assert_refused
  out=$(land 2>&1) || true
  case "$out" in *"verdict check refused fm/local-task@$X: no verdict for current patch"*) ;; *) fail "the landing refusal did not carry the check's reason: $out" ;; esac

  printf '0\n' > "$CASE/verdict-exit"
  out=$(verdict_check 2>&1) || fail "a passing verdict check refused: $out"
  [ "$(tail -1 "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $BASE $X" ] \
    || fail "the check was not called with the worktree, no-pr, the task's verdict folder, the base and the head: $(tail -1 "$CASE/verdict.log")"
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a passed ready head still read pending'
  : > "$CASE/verdict.log"
  land >/dev/null || fail 'a head whose check passes did not land'
  [ "$(cat "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $BASE $X" ] \
    || fail "the landing did not run the check itself on the base and the head: $(cat "$CASE/verdict.log")"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use the checked head'
  pass 'a verdict-required local-only head reads pending until the check passes, keeps a refusal reason, and the landing reruns the check before it lands'
}

# The landing trusts no recorded pass: when the check refuses at landing time,
# even with a pass recorded (as an older, overlapping check can leave one), the
# head does not land; the landing checks the base it lands on, refuses if that
# base moves while its check runs, and refuses a base it cannot resolve.
test_landing_trusts_only_its_own_check() {
  local out reason default y
  make_case verdict-base
  printf 'require_verdict=1\n' >> "$META"
  cat > "$CASE/verdict-check" <<SH
#!/bin/sh
printf '%s\\n' "\$*" >> "$CASE/verdict.log"
[ ! -e "$CASE/advance-base" ] || { git -C "$PROJ" merge -q --ff-only "$X" && rm -f "$CASE/advance-base"; }
[ ! -e "$CASE/refuse" ] || { echo 'latest verdict is FAIL' >&2; exit 3; }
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
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a passed ready head still read pending'

  : > "$CASE/refuse"
  out=$(land 2>&1) && fail "a head landed although its latest verdict check refused: $out"
  case "$out" in *'latest verdict is FAIL'*) ;; *) fail "the landing refusal did not carry the check's reason: $out" ;; esac
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'a refused landing moved the branch'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'a head still read ready after the landing check refused it'
  [ "$reason" = "verdict check refused fm/local-task@$y: latest verdict is FAIL" ] \
    || fail "the pending reading did not carry the landing's refusal: $reason"
  rm -f "$CASE/refuse"

  : > "$CASE/advance-base"
  default=$(git -C "$PROJ" symbolic-ref --short HEAD)
  out=$(land 2>&1) && fail "a head landed on a base that moved while its check ran: $out"
  case "$out" in *"$default moved while the verdict check for task local-task ran"*) ;; *) fail "the moved-base refusal did not say the base moved: $out" ;; esac
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the moved-base refusal moved the branch'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'a pass made on the old base still read as passed after the base moved'
  [ "$reason" = 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' ] \
    || fail "the moved-base reading did not name the command to run: $reason"

  git -C "$PROJ" branch -q -m "$default" trunk-renamed
  out=$(verdict_check 2>&1) && fail "a check with no resolvable base passed: $out"
  case "$out" in *'cannot be resolved for the verdict check'*) ;; *) fail "the unresolvable-base refusal did not say why: $out" ;; esac
  git -C "$PROJ" branch -q -m trunk-renamed "$default"
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'an earlier pass stood after a rerun was refused'
  case "$reason" in 'verdict check refused '*'cannot be resolved for the verdict check') ;; *) fail "the pending reading did not carry the refused rerun: $reason" ;; esac

  : > "$CASE/verdict.log"
  land >/dev/null || fail 'a head whose check passes on the moved base did not land'
  [ "$(cat "$CASE/verdict.log")" = "$WT no-pr $HOME_DIR/data/local-task/verdicts $X $y" ] \
    || fail "the landing did not check the head against the moved base: $(cat "$CASE/verdict.log")"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$y" ] || fail 'landing did not use the checked head'
  fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task >/dev/null && fail 'a landed head read as needing another verdict check'
  pass 'a landing ignores a recorded pass, lands only when its own check passes on the base it lands on, and a landed head stays passed'
}

# A done report with no new commit pins the base tip itself; that head is not
# "already landed" until a check has passed for it.
test_unchecked_head_on_the_base_tip_is_not_ready() {
  local reason
  make_case verdict-no-commit
  git -C "$WT" reset -q --hard "$BASE"
  printf 'require_verdict=1\n' >> "$META"
  record_done || fail 'done head was not accepted'
  [ "$(fm_dod_local_done_head "$META")" = "$BASE" ] || fail 'the fixture did not pin the base tip'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) \
    || fail 'a head on the base tip read ready with no verdict check ever passed'
  [ "$reason" = 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' ] \
    || fail "the pending reason did not name the command to run: $reason"
  pass 'a done head already on the base tip still needs a passing verdict check before it reads ready'
}

# A relative data folder would let a check that runs from the task worktree
# read a folder the worker controls, so the check and the landing refuse it
# before the command runs.
test_relative_verdict_folder_is_refused() {
  local out
  make_case verdict-relative
  printf 'require_verdict=1\n' >> "$META"
  printf '#!/bin/sh\nprintf ran >> "%s"\n' "$CASE/verdict.log" > "$CASE/verdict-check"
  chmod +x "$CASE/verdict-check"
  printf '%s\n' "$CASE/verdict-check" > "$HOME_DIR/config/verdict-check"
  record_done || fail 'done head was not accepted'
  out=$(cd "$HOME_DIR" && FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE=data FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "$ROOT/bin/fm-verdict-check.sh" local-task 2>&1) && fail "a check with a relative verdict folder passed: $out"
  case "$out" in *"verdict folder 'data/local-task/verdicts' is not absolute; set FM_DATA_OVERRIDE"*) ;; *) fail "the check refusal did not name the relative folder and the variable: $out" ;; esac
  out=$(cd "$HOME_DIR" && FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE=data FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "$ROOT/bin/fm-merge-local.sh" local-task 2>&1) && fail "a landing with a relative verdict folder succeeded: $out"
  case "$out" in *"is not absolute; set FM_DATA_OVERRIDE"*) ;; *) fail "the landing refusal did not name the variable: $out" ;; esac
  [ ! -e "$CASE/verdict.log" ] || fail 'the check command ran with a relative verdict folder'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'the refused landing moved the branch'
  pass 'a relative verdict folder is refused by the check and the landing before the command runs'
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

rerecord() {  # <head>
  FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "$ROOT/bin/fm-rerecord-local-head.sh" local-task "$1"
}

# Advance local main with a real change, then rebase the worker branch onto it.
# Sets BASE to the new main tip and X2 to the rebased head.
move_main_and_rebase() {
  printf 'main moved\n' > "$PROJ/moved.txt"
  git -C "$PROJ" add moved.txt
  git -C "$PROJ" commit -q -m M
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" rebase -q main
  X2=$(git -C "$WT" rev-parse HEAD)
  [ "$X2" != "$X" ] || fail 'rebase fixture did not produce a new head'
}

# A done head latched before main moved: the rebased head refuses until
# firstmate re-records it, a second done never re-records it, and after the
# re-record exactly that head lands, with the re-record logged in the metadata.
test_rebased_head_lands_after_rerecord() {
  local out
  make_case rebased
  record_done || fail 'done head was not accepted'
  move_main_and_rebase
  assert_refused
  out=$(record_done 2>&1) && fail 'a second done report re-recorded the rebased head'
  assert_contains "$out" 'a rebased head is re-recorded with bin/fm-rerecord-local-head.sh' 'the second-done refusal did not name the re-record path'
  assert_equals "$X" "$(fm_dod_local_done_head "$META")" 'a second done changed the recorded head'
  assert_no_regex '^local_done_rerecord=' "$META" 'a second done logged a re-record'

  out=$(rerecord "$X2" 2>&1) || fail "re-recording the rebased head refused: $out"
  assert_equals "$X2" "$(fm_dod_local_done_head "$META")" 'the re-record did not replace the recorded head'
  grep -Eq "^local_done_rerecord=[0-9]+ $X $X2\$" "$META" || fail "the re-record was not logged: $(cat "$META")"
  out=$(rerecord "$X2" 2>&1) || fail "re-recording the same head again refused: $out"
  assert_equals 1 "$(grep -c '^local_done_rerecord=' "$META")" 'repeating the same re-record logged it twice'

  out=$(land 2>&1) || fail "the re-recorded head did not land: $out"
  assert_equals "$X2" "$(git -C "$PROJ" rev-parse HEAD)" 'landing did not use the re-recorded head'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'landing left a dirty checkout'
  pass 'a rebased head refuses until re-recorded, a second done never re-records it, and the re-recorded head lands'
}

# A task with a recorded base branch re-records a head rebased onto that branch,
# even when it has diverged from the default branch, and lands it there.
test_rebased_head_on_recorded_base_rerecords_and_lands() {
  local out main feature_tip
  make_case rerecord-based
  main=$(git -C "$PROJ" branch --show-current)
  git -C "$PROJ" checkout -q -b feature
  printf 'on the base\n' > "$PROJ/base.txt"
  git -C "$PROJ" add base.txt
  git -C "$PROJ" commit -q -m B
  git -C "$PROJ" checkout -q "$main"
  printf 'main diverged\n' > "$PROJ/main-only.txt"
  git -C "$PROJ" add main-only.txt
  git -C "$PROJ" commit -q -m M
  git -C "$PROJ" checkout -q feature
  printf 'base_branch=feature\n' >> "$META"
  record_done || fail 'based done head was not accepted'
  printf 'base moved\n' > "$PROJ/base2.txt"
  git -C "$PROJ" add base2.txt
  git -C "$PROJ" commit -q -m B2
  feature_tip=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" rebase -q feature || fail 'could not rebase the ship onto the base branch'
  X2=$(git -C "$WT" rev-parse HEAD)

  out=$(rerecord "$X2" 2>&1) || fail "a head rebased onto the recorded base was refused: $out"
  assert_equals "$X2" "$(fm_dod_local_done_head "$META")" 'the re-record did not replace the recorded head'
  out=$(land 2>&1) || fail "the re-recorded head did not land on the recorded base: $out"
  assert_equals "$X2" "$(git -C "$PROJ" rev-parse feature)" 'the base branch was not fast-forwarded to the re-recorded head'
  git -C "$PROJ" merge-base --is-ancestor "$feature_tip" "$X2" || fail 'the landed head dropped the base branch tip'
  [ ! -e "$PROJ/main-only.txt" ] || fail 'landing on the base branch brought in default-branch content'
  pass 'a head rebased onto a recorded base branch re-records against that branch and lands there'
}

# Every re-record precondition refuses without changing the recorded head, and
# a branch that moves after the re-record refuses at landing.
test_rerecord_refusals() {
  local out y amended
  make_case rerecord-unlatched
  out=$(rerecord "$X" 2>&1) && fail "a head was re-recorded with no accepted done: $out"
  assert_contains "$out" 'no valid recorded done head' 'the unlatched refusal did not say why'
  assert_no_regex '^local_done_head=' "$META" 'a re-record created a first head'

  make_case rerecord-on-top
  record_done || fail 'done head was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  y=$(git -C "$WT" rev-parse HEAD)
  out=$(rerecord "$y" 2>&1) && fail "a commit on top of the recorded head was re-recorded: $out"
  assert_contains "$out" 'revised work, not a rebase' 'the on-top refusal did not say why'
  assert_equals "$X" "$(fm_dod_local_done_head "$META")" 'the on-top refusal changed the recorded head'

  make_case rerecord-not-tip
  record_done || fail 'done head was not accepted'
  move_main_and_rebase
  out=$(rerecord "$BASE" 2>&1) && fail "a head that is not the branch tip was re-recorded: $out"
  assert_contains "$out" "is at $X2, not $BASE" 'the not-tip refusal did not name the branch tip'
  out=$(rerecord "${X2:0:12}" 2>&1) && fail "an abbreviated head was re-recorded: $out"
  assert_equals "$X" "$(fm_dod_local_done_head "$META")" 'a refused re-record changed the recorded head'
  rerecord "$X2" >/dev/null || fail 'the rebased head was not re-recorded'
  git -C "$WT" commit -q --allow-empty -m Z
  assert_refused

  make_case rerecord-not-rebased
  record_done || fail 'done head was not accepted'
  printf 'main moved\n' > "$PROJ/moved.txt"
  git -C "$PROJ" add moved.txt
  git -C "$PROJ" commit -q -m M
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" commit -q --amend -m X-amended
  amended=$(git -C "$WT" rev-parse HEAD)
  out=$(rerecord "$amended" 2>&1) && fail "a head that is not a fast-forward of main was re-recorded: $out"
  assert_contains "$out" 'is not a fast-forward of the landing branch tip' 'the not-rebased refusal did not say why'
  assert_equals "$X" "$(fm_dod_local_done_head "$META")" 'the not-rebased refusal changed the recorded head'
  pass 'a re-record refuses with no accepted done, on top of the recorded head, off the branch tip, abbreviated, or not rebased, and a later branch move still refuses'
}

# A re-record grants no approval: a task still held for the captain stays
# refused after its head is re-recorded.
test_rerecord_keeps_captain_hold() {
  local out
  make_case rerecord-held
  record_done || fail 'done head was not accepted'
  move_main_and_rebase
  rerecord "$X2" >/dev/null || fail 'the rebased head was not re-recorded'
  cp -R "$ROOT/bin" "$CASE/toolbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CASE/toolbin/fm-captain-hold.sh"
  out=$(MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" land 2>&1) && fail "a held task landed after a re-record: $out"
  assert_contains "$out" 'still held for the captain' 'the held refusal did not say why'
  assert_equals "$BASE" "$(git -C "$PROJ" rev-parse HEAD)" 'the held refusal moved main'
  pass 'a re-record leaves a captain hold in force'
}

# A --require-verdict task's pass on the old head does not carry over: the
# re-record drops it, the new head reads pending, and the landing runs the
# check on the new base and the new head and refuses when it refuses.
test_rerecord_rechecks_verdict() {
  local out reason
  make_case rerecord-verdict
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
  printf '0\n' > "$CASE/verdict-exit"
  record_done || fail 'done head was not accepted'
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" bash "$ROOT/bin/fm-verdict-check.sh" local-task >/dev/null \
    || fail 'the verdict check on the old head did not pass'
  move_main_and_rebase
  rerecord "$X2" >/dev/null || fail 'the rebased head was not re-recorded'
  assert_absent "$HOME_DIR/state/local-task.verdict-passed" 'the old head pass survived the re-record'
  reason=$(fm_dod_verdict_pending "$META" "$HOME_DIR/state" local-task) || fail 'the re-recorded head read as already checked'
  assert_equals 'ready branch not yet through the verdict check; run bin/fm-verdict-check.sh local-task' "$reason" 'the pending reason changed'

  printf '3\n' > "$CASE/verdict-exit"
  : > "$CASE/verdict.log"
  out=$(land 2>&1) && fail "a re-recorded head landed although its check refused: $out"
  assert_contains "$out" "verdict check refused fm/local-task@$X2: no verdict for current patch" 'the refusal did not name the new head'
  assert_equals "$BASE" "$(git -C "$PROJ" rev-parse HEAD)" 'the refused landing moved main'

  printf '0\n' > "$CASE/verdict-exit"
  : > "$CASE/verdict.log"
  out=$(land 2>&1) || fail "a re-recorded head whose check passes did not land: $out"
  assert_equals "$WT no-pr $HOME_DIR/data/local-task/verdicts $BASE $X2" "$(cat "$CASE/verdict.log")" \
    'the landing did not check the new base and the new head'
  assert_equals "$X2" "$(git -C "$PROJ" rev-parse HEAD)" 'landing did not use the re-recorded head'
  pass 'a re-record drops the old verdict pass and the landing checks the new head'
}

# A task with a recorded base lands its accepted done head on that local
# branch: a checkout on another branch refuses, a ship branch advanced past the
# done head still refuses there, and the default branch never moves.
test_recorded_base_lands_the_done_head_on_that_branch() {
  local main out rc
  make_case based
  main=$(git -C "$PROJ" branch --show-current)
  git -C "$PROJ" branch feature "$BASE"
  printf 'base_branch=feature\n' >> "$META"
  record_done || fail 'based done head was not accepted'
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'based readiness did not pin X'

  rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a based task landed while the checkout was on $main: $out"
  assert_contains "$out" "recorded base branch 'feature'" 'the wrong-branch refusal did not name the recorded base'
  [ "$(git -C "$PROJ" rev-parse "$main")" = "$BASE" ] || fail 'the wrong-branch refusal moved the default branch'
  [ "$(git -C "$PROJ" rev-parse feature)" = "$BASE" ] || fail 'the wrong-branch refusal moved the base branch'

  git -C "$PROJ" checkout -q feature || fail 'could not check out the base branch'
  git -C "$WT" commit -q --allow-empty -m Y
  assert_refused
  [ "$(git -C "$PROJ" rev-parse feature)" = "$BASE" ] || fail 'an advanced ship branch moved the base branch'

  git -C "$WT" reset -q --hard "$X"
  out=$(land 2>&1) || fail "the accepted done head did not land on the recorded base: $out"
  assert_contains "$out" 'into local feature' 'the landing did not report the base branch'
  [ "$(git -C "$PROJ" rev-parse feature)" = "$X" ] || fail 'the base branch was not fast-forwarded to X'
  [ "$(git -C "$PROJ" rev-parse "$main")" = "$BASE" ] || fail 'landing on the base branch moved the default branch'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  pass 'a recorded base lands exactly the accepted done head there and refuses any other checkout branch'
}

# A tag that shares the recorded base's name must not stand in for the branch:
# the fast-forward starts from the branch tip and leaves a clean checkout.
test_recorded_base_shadowed_by_a_tag_lands_on_the_branch() {
  local out tip
  make_case based-tag
  git -C "$PROJ" checkout -q -b feature
  printf 'on the base\n' > "$PROJ/base.txt"
  git -C "$PROJ" add base.txt
  git -C "$PROJ" commit -q -m B
  tip=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" rebase -q "$tip" >/dev/null || fail 'could not rebase the ship onto the base branch'
  X=$(git -C "$WT" rev-parse HEAD)
  git -C "$PROJ" tag feature "$BASE"
  printf 'base_branch=feature\n' >> "$META"
  record_done || fail 'based done head was not accepted'

  out=$(land 2>&1) || fail "a tag named like the base blocked the landing: $out"
  assert_contains "$out" "into local feature ($tip -> " 'the landing did not start from the base branch tip'
  [ "$(git -C "$PROJ" rev-parse refs/heads/feature)" = "$X" ] || fail 'the base branch was not fast-forwarded to X'
  [ "$(git -C "$PROJ" rev-parse refs/tags/feature)" = "$BASE" ] || fail 'the landing moved the tag'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "the landing left a dirty checkout: $(git -C "$PROJ" status --porcelain)"
  [ "$(cat "$PROJ/base.txt")" = 'on the base' ] || fail 'the landing dropped the base branch content'
  pass 'a same-named tag does not displace the recorded base branch it lands on'
}

fm_test_run test_two_tasks_cannot_undo_a_same_tree_landing test_branch_advance_does_not_change_approval \
  test_missing_and_malformed_head_refuse test_change_after_hold_check_refuses \
  test_diverged_default_refuses test_change_during_approval_check_refuses \
  test_snapshot_cannot_pin_a_replacement_task test_done_recording_preserves_caller_locks \
  test_verdict_required_landing test_landing_trusts_only_its_own_check \
  test_unchecked_head_on_the_base_tip_is_not_ready test_relative_verdict_folder_is_refused \
  test_unflagged_task_has_no_verdict_gate test_rebased_head_lands_after_rerecord \
  test_rerecord_refusals test_rerecord_keeps_captain_hold test_rerecord_rechecks_verdict \
  test_rebased_head_on_recorded_base_rerecords_and_lands \
  test_control_locked_done_recording_takes_metadata_lock \
  test_recorded_base_lands_the_done_head_on_that_branch test_recorded_base_shadowed_by_a_tag_lands_on_the_branch
