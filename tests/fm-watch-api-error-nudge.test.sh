#!/usr/bin/env bash
# Behavior tests for the API-error stop law (bin/fm-api-error-lib.sh, wired in
# bin/fm-watch.sh): a worker whose turn a retryable harness API error ended is
# sent the fixed continue message through its steering inbox on a backoff
# schedule, even under a paused-until declaration, and firstmate is woken only
# once those attempts are spent. Panes are real Claude Code 2.1.337 captures
# (tests/captures/claude-2.1.337-api-error/); tmux is a fake that serves them and
# logs every keystroke the watcher sends.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-api-error-lib.sh
. "$ROOT/bin/fm-api-error-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-api-error-nudge-tests)
CAPS="$ROOT/tests/captures/claude-2.1.337-api-error"
WINDOW="test:fm-worker"
TASK=worker

# A fake tmux that serves the capture file and records each send-keys call as
# one "<epoch> <args>" line, so a test sees exactly what reached the pane.
install_logging_tmux() {  # <fakebin>
  cat > "$1/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"; exit 0 ;;
  capture-pane) cat "$FM_FAKE_TMUX_CAPTURE"; exit 0 ;;
  send-keys) shift; printf '%s %s\n' "$(date +%s)" "$*" >> "$FM_FAKE_TMUX_SENDLOG"; exit 0 ;;
  display-message)
    case "$*" in *pane_current_command*) printf 'claude\n'; exit 0 ;; esac
    exit 1 ;;
esac
exit 1
SH
  chmod +x "$1/tmux"
}

# make_worker <name> <pane-fixture> <status-line>: a Claude ship whose pane has
# already been seen once at this exact capture, so the first poll finds it
# stable. Prints the case dir.
make_worker() {
  local dir state key
  dir=$(make_case "$1")
  state="$dir/state"
  install_logging_tmux "$dir/fakebin"
  cp "$2" "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$WINDOW" > "$state/$TASK.meta"
  printf '%s\n' "$3" > "$state/$TASK.status"
  prime_status_seen "$state" "$state/$TASK.status"
  key=$(watch_window_key "$WINDOW")
  hash_text "$(cat "$dir/pane.txt")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$dir/sent.log"
  printf '%s\n' "$dir"
}

run_watch() {  # <dir> [extra env assignments...]
  local dir=$1
  shift
  watch_bg "$dir/state" "$dir/fakebin" "$dir/watch.out" env \
    FM_FAKE_TMUX_WINDOW="$WINDOW" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_SENDLOG="$dir/sent.log" FM_PAUSE_RESURFACE_SECS=99999 "$@"
}

doorbells() { grep -c 'Firstmate instruction waiting' "$1/sent.log" 2>/dev/null || true; }
records() { find "$1/state/$TASK.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }

# wait_doorbells <dir> <count> [ticks]: until <count> doorbells were typed.
wait_doorbells() {
  local i=0
  while [ "$i" -lt "${3:-150}" ]; do
    [ "$(doorbells "$1")" -ge "$2" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# cycles <dir> <pid> <n>: <n> complete poll cycles with the watcher still alive.
cycles() {
  local i=0
  while [ "$i" -lt "$3" ]; do
    wait_poll_cycle "$1/state" "$2" || return 1
    i=$((i + 1))
  done
}

until_utc() { date -u -d "@$(( $(date +%s) + 7200 ))" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -r "$(( $(date +%s) + 7200 ))" +%Y-%m-%dT%H:%MZ; }

# A session started with `claude -n <name>` titles the rule above the composer;
# both signals must survive that shape.
test_named_session_titled_rule_is_recognized() {
  local pane titled out
  titled='─────────────────────── worker ─'
  pane=$(awk -v t="$titled" '{ l[NR] = $0 } END { for (i = 1; i <= NR; i++) { if (i < NR && index(l[i], "─") == 1 && index(l[i + 1], "❯") == 1) print t; else print l[i] } }' "$CAPS/529-overloaded.pane")
  printf '%s\n' "$pane" | grep -qF "$titled" || fail "the titled-rule fixture was not built"
  out=$(fm_api_error_stop_line claude "$pane") || fail "a named session's 529 stop was not recognized"
  case "$out" in "API Error: Repeated 529"*) ;; *) fail "a named session's error row was not read: $out" ;; esac
  out=$(fm_api_error_stop_line claude "$(printf '%s\n' "$pane" | tail -n 4)") \
    || fail "a named session's resend placeholder alone was not recognized"
  pass "a named session's titled composer rule keeps both API-error signals readable"
}

test_paused_529_stop_is_nudged_backed_off_then_escalated() {
  local dir pid t1 t2 t3 body
  dir=$(make_worker paused-529 "$CAPS/529-overloaded.pane" \
    "paused: final verification, second opinion running until $(until_utc)")
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 4 8' FM_API_ERROR_NUDGE_SETTLE_SECS=1
  pid=$!
  wait_doorbells "$dir" 1 || { reap "$pid"; fail "a paused worker stopped on a 529 got no continue doorbell: $(cat "$dir/watch.out")"; }
  [ "$(records "$dir")" = 1 ] || { reap "$pid"; fail "the first attempt should write exactly one inbox record"; }
  body=$(fm_task_inbox_body "$(find "$dir/state/$TASK.inbox" -maxdepth 1 -name '*.msg' | head -n 1)")
  case "$body" in *"Continue the task"*) ;; *) reap "$pid"; fail "the inbox record is not the continue message: $body" ;; esac
  [ ! -s "$dir/watch.out" ] || { reap "$pid"; fail "the first attempt must not wake firstmate: $(cat "$dir/watch.out")"; }

  wait_for_exit "$pid" 200 || { reap "$pid"; fail "the watcher never woke firstmate after the third attempt"; }
  [ "$(doorbells "$dir")" = 3 ] || fail "expected exactly 3 continue doorbells before the wake, got $(doorbells "$dir")"
  [ "$(records "$dir")" = 1 ] || fail "every attempt of one stop should ring the same record, found $(records "$dir")"
  t1=$(grep 'Firstmate instruction waiting' "$dir/sent.log" | sed -n 1p | cut -d' ' -f1)
  t2=$(grep 'Firstmate instruction waiting' "$dir/sent.log" | sed -n 2p | cut -d' ' -f1)
  t3=$(grep 'Firstmate instruction waiting' "$dir/sent.log" | sed -n 3p | cut -d' ' -f1)
  # The schedule anchors on the attempt time recorded before each ring, while
  # this log stamps the keystroke after the ring's pre-checks and settle, in
  # whole seconds, so a gap may read up to 2s short of its delay. A ring that
  # did not back off arrives one 1s poll later, far below either bound.
  [ $((t2 - t1)) -ge 2 ] || fail "the second attempt did not back off its 4s delay ($t1 -> $t2)"
  [ $((t3 - t2)) -ge 6 ] || fail "the third attempt did not back off its 8s delay ($t2 -> $t3)"
  [ $((t3 - t2)) -gt $((t2 - t1)) ] || fail "the backoff did not grow between attempts ($t1 -> $t2 -> $t3)"
  grep -F "stale: $WINDOW (stopped by harness API error after 3 automatic continue attempts: API Error: Repeated 529 Overloaded errors." "$dir/watch.out" >/dev/null \
    || fail "the wake does not name the API error: $(cat "$dir/watch.out")"
  FM_STATE_OVERRIDE="$dir/state" "$DRAIN" 2>/dev/null | grep -F "stopped by harness API error" >/dev/null \
    || fail "the API-error wake was not queued for firstmate"
  pass "a paused worker stopped on a 529 is nudged 3 times with backoff, then firstmate is woken naming the error"
}

test_attempt_count_survives_a_watcher_restart() {
  local dir pid
  dir=$(make_worker restart-529 "$CAPS/529-overloaded.pane" "working: implementing")
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 600 600'
  pid=$!
  wait_doorbells "$dir" 1 || { reap "$pid"; fail "no first continue doorbell before the restart"; }
  reap "$pid"
  ack_stopped_cycle "$dir/state" >/dev/null 2>&1 || true
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 600 600'
  pid=$!
  cycles "$dir" "$pid" 2 || { reap "$pid"; fail "the restarted watcher exited: $(cat "$dir/watch.out")"; }
  reap "$pid"
  [ "$(doorbells "$dir")" = 1 ] || fail "a watcher restart repeated the attempt ($(doorbells "$dir") doorbells)"
  [ ! -s "$dir/watch.out" ] || fail "a restart inside the backoff must not wake firstmate: $(cat "$dir/watch.out")"
  pass "a watcher restart neither repeats nor resets a counted continue attempt"
}

test_normal_paused_idle_pane_is_not_steered() {
  local dir pid
  dir=$(make_worker paused-idle "$CAPS/529-overloaded.pane" \
    "paused: waiting on CI until $(until_utc)")
  # The same real pane after a normal turn: the error answered by a finished
  # reply, idle composer. Hand-built from the real rows.
  {
    sed -n '1,4p' "$CAPS/529-overloaded.pane"
    printf '\n❯ : Firstmate instruction waiting: list your steering inbox\n\n⏺ Done for now; waiting on CI.\n\n'
    printf '────────────────────────────────────────\n❯\302\240\n────────────────────────────────────────\n  ⏵⏵ auto mode on (shift+tab to cycle)\n'
  } > "$dir/pane.txt"
  hash_text "$(cat "$dir/pane.txt")" > "$dir/state/.hash-$(watch_window_key "$WINDOW")"
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 0 0' FM_API_ERROR_NUDGE_SETTLE_SECS=0
  pid=$!
  cycles "$dir" "$pid" 2 \
    || { reap "$pid"; fail "a normal paused idle pane made the watcher exit: $(cat "$dir/watch.out")"; }
  reap "$pid"
  [ "$(doorbells "$dir")" = 0 ] || fail "a pane whose last output is a normal reply was steered"
  [ "$(records "$dir")" = 0 ] || fail "a pane whose last output is a normal reply got an inbox record"
  pass "a normal paused idle pane, even with an older API error above, is never steered"
}

test_non_retryable_error_is_not_steered() {
  local dir pid
  dir=$(make_worker paused-400 "$CAPS/400-invalid-request.pane" \
    "paused: waiting on CI until $(until_utc)")
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 0 0' FM_API_ERROR_NUDGE_SETTLE_SECS=0
  pid=$!
  cycles "$dir" "$pid" 2 \
    || { reap "$pid"; fail "a 400 stop made the watcher exit: $(cat "$dir/watch.out")"; }
  reap "$pid"
  [ "$(doorbells "$dir")" = 0 ] || fail "a pane ending on a non-retryable 400 was steered"
  pass "a pane ending on a non-retryable API error (400) is never steered"
}

test_resumed_worker_resets_the_count() {
  local dir pid rec
  dir=$(make_worker resume-529 "$CAPS/529-overloaded.pane" \
    "paused: final verification, second opinion running until $(until_utc)")
  run_watch "$dir" FM_API_ERROR_NUDGE_DELAYS='0 600 600'
  pid=$!
  wait_doorbells "$dir" 1 || { reap "$pid"; fail "no first continue doorbell"; }
  # The worker resumes: it reads and acknowledges the continue record and its
  # pane moves on to new output.
  rec=$(find "$dir/state/$TASK.inbox" -maxdepth 1 -name '*.msg' | head -n 1)
  mv "$rec" "$dir/state/$TASK.inbox/handled/"
  {
    sed -n '1,4p' "$CAPS/529-overloaded.pane"
    printf '\n⏺ Reading the inbox and resuming.\n\n'
    printf '────────────────────────────────────────\n❯\302\240\n────────────────────────────────────────\n  ⏵⏵ auto mode on (shift+tab to cycle)\n'
  } > "$dir/pane.txt"
  cycles "$dir" "$pid" 3 \
    || { reap "$pid"; fail "the watcher exited while the worker resumed: $(cat "$dir/watch.out")"; }
  # A later, separate 529 stop starts a fresh episode: its first attempt is due
  # at once (delay 0), which a kept count of 1 would hold for 600s.
  cp "$CAPS/529-overloaded.pane" "$dir/pane.txt"
  wait_doorbells "$dir" 2 || { reap "$pid"; fail "a resumed worker's count was not reset: no fresh attempt for a new stop"; }
  reap "$pid"
  [ "$(records "$dir")" = 1 ] || fail "the new episode should write its own continue record"
  [ ! -s "$dir/watch.out" ] || fail "a fresh episode's first attempt must not wake firstmate: $(cat "$dir/watch.out")"
  pass "a worker that resumes and produces new output resets the attempt count"
}

test_named_session_titled_rule_is_recognized
test_paused_529_stop_is_nudged_backed_off_then_escalated
test_attempt_count_survives_a_watcher_restart
test_normal_paused_idle_pane_is_not_steered
test_non_retryable_error_is_not_steered
test_resumed_worker_resets_the_count
