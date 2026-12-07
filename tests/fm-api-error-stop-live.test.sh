#!/usr/bin/env bash
# Token-free installed Claude Code guard for the API-error stop law
# (bin/fm-api-error-lib.sh; live-harness-optin family).
#
# The law reads vendor-rendered rows: the `API Error:` line Claude Code prints
# when a retryable API failure ends a turn, and the `Resend your message to try
# again` composer placeholder it shows after one. tests/fm-watch-api-error-nudge.test.sh
# pins the logic on captured bytes; only the installed binary can prove those
# rows still render that way. This guard launches the installed `claude` in an
# isolated tmux server against a capture-only local server
# (tests/fixtures/fm-claude-request-capture.py) that answers every request 529,
# so no model is called and no tokens are spent, and requires:
#   1. the detector to recognize the real stopped pane through EACH signal on
#      its own: the transcript's error line, and the composer placeholder;
#   2. the tmux composer read to classify that placeholder `empty`, so the
#      continue doorbell is typed rather than deferred as pending text;
#   3. a real steering-inbox doorbell rung into that pane to be submitted.
# It fails naming the Claude Code version. Refresh
# docs/verification/runtime-backends.md ("Claude API-error stop") from its
# output after every Claude Code upgrade.
#
# The launch gets a clean environment, a private config directory and a
# synthetic API key, so it needs no login and cannot reach any endpoint but the
# capture server. Enabled by default wherever claude, tmux and python3 are
# installed; FM_API_ERROR_STOP_LIVE=1 makes an absent tool a failure, =0 skips.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_API_ERROR_STOP_LIVE claude tmux python3

TMP_ROOT=$(fm_test_tmproot fm-api-error-stop-live)
SOCKET="fm-api-error-stop-$$"
TARGET="apierr:claude"
VERSION=$(claude --version 2>/dev/null | head -n 1)
[ -n "$VERSION" ] || VERSION='version-unknown'
CAPTURE_PID=''

stop_all() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  [ -z "$CAPTURE_PID" ] || kill "$CAPTURE_PID" 2>/dev/null || true
  CAPTURE_PID=''
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap 'stop_all; fm_test_cleanup' EXIT
fail() { printf 'not ok - claude %s: %s\n' "$VERSION" "$1" >&2; exit 1; }

# The libraries under test reach tmux by its bare name; a PATH shim keeps every
# call on the private socket, away from any live fleet.
mkdir -p "$TMP_ROOT/shim"
REAL_TMUX=$(command -v tmux)
printf '#!/usr/bin/env bash\nexec "%s" -L "%s" "$@"\n' "$REAL_TMUX" "$SOCKET" > "$TMP_ROOT/shim/tmux"
chmod +x "$TMP_ROOT/shim/tmux"
PATH="$TMP_ROOT/shim:$PATH"
# shellcheck source=bin/fm-tmux-lib.sh
. "$ROOT/bin/fm-tmux-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-api-error-lib.sh
. "$ROOT/bin/fm-api-error-lib.sh"

python3 "$ROOT/tests/fixtures/fm-claude-request-capture.py" "$TMP_ROOT/port" "$TMP_ROOT/requests.jsonl" &
CAPTURE_PID=$!
for _ in $(seq 1 50); do [ -s "$TMP_ROOT/port" ] && break; sleep 0.1; done
[ -s "$TMP_ROOT/port" ] || fail "the 529 capture server did not start"
PORT=$(cat "$TMP_ROOT/port")

# A private config directory that has finished onboarding, approved the
# synthetic key, and trusts the work directory, so the first screen is the
# composer rather than a setup dialog.
KEY=sk-ant-synthetic-capture-only
mkdir -p "$TMP_ROOT/work" "$TMP_ROOT/home" "$TMP_ROOT/claude-config"
printf '{"hasCompletedOnboarding":true,"theme":"dark","customApiKeyResponses":{"approved":["%s"],"rejected":[]},"projects":{"%s":{"hasTrustDialogAccepted":true,"hasCompletedProjectOnboarding":true}}}\n' \
  "${KEY: -20}" "$TMP_ROOT/work" > "$TMP_ROOT/claude-config/.claude.json"
cat > "$TMP_ROOT/run-claude.sh" <<SH
#!/usr/bin/env bash
cd "$TMP_ROOT/work" || exit 1
exec env -i PATH="$PATH" HOME="$TMP_ROOT/home" TERM=xterm-256color \
  CLAUDE_CONFIG_DIR="$TMP_ROOT/claude-config" ANTHROPIC_API_KEY=$KEY \
  ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT" DISABLE_AUTOUPDATER=1 \
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude
SH
chmod +x "$TMP_ROOT/run-claude.sh"
tmux new-session -d -s apierr -n claude -x 160 -y 45 "$TMP_ROOT/run-claude.sh" \
  || fail "could not launch in the isolated tmux server"

plain() { tmux capture-pane -p -t "$TARGET" -S -40 2>/dev/null; }
# wait_for <seconds> <command...>: poll until the command succeeds.
wait_for() {
  local limit=$(( $1 * 2 )) i=0
  shift
  while [ "$i" -lt "$limit" ]; do
    "$@" && return 0
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}
composer_ready() { [ "$(fm_tmux_composer_state "$TARGET")" = empty ]; }
stopped() { fm_api_error_stop_line claude "$(plain)" >/dev/null; }

wait_for 30 composer_ready || fail "the composer never became ready: $(plain | tail -n 8)"
tmux send-keys -t "$TARGET" -l 'say hi'
tmux send-keys -t "$TARGET" Enter
wait_for 120 stopped || fail "the 529 stop was not recognized: $(plain | tail -n 10)"
[ -s "$TMP_ROOT/requests.jsonl" ] || fail "claude sent no model request, so nothing was verified"
sleep 2
screen=$(plain)

# Signal 1 alone: the transcript above the composer, composer rows removed.
transcript=$(printf '%s\n' "$screen" | awk '{ l[NR] = $0 } END { n = NR; while (n > 0 && l[n] !~ /^❯/) n--; for (i = 1; i < n - 1; i++) print l[i] }')
err=$(fm_api_error_stop_line claude "$transcript") \
  || fail "the transcript's error line alone was not recognized: $(printf '%s\n' "$transcript" | grep -F 'API Error' | tail -n 1)"
case "$err" in "API Error:"*529*) ;; *) fail "the recognized error line does not name the 529: $err" ;; esac
# Signal 2 alone: only the composer rows.
composer_rows=$(printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -n 4)
placeholder=$(fm_api_error_stop_line claude "$composer_rows") \
  || fail "the composer placeholder alone was not recognized: $(printf '%s\n' "$composer_rows" | grep '^❯')"
case "$placeholder" in *"$FM_API_ERROR_CLAUDE_RESEND"*) ;; *) fail "unexpected placeholder verdict: $placeholder" ;; esac

cstate=$(fm_tmux_composer_state "$TARGET")
[ "$cstate" = empty ] || fail "the API-error placeholder composer reads '$cstate', so the continue doorbell would not be typed"

mkdir -p "$TMP_ROOT/state"
rec=$(fm_task_inbox_write "$TMP_ROOT/state" probe "$FM_API_ERROR_NUDGE_MESSAGE" fire-and-forget) \
  || fail "could not write the continue record"
rc=0
fm_task_inbox_ring tmux "$TARGET" "$rec" || rc=$?
[ "$rc" -eq 0 ] || fail "the continue doorbell ring returned $rc on the stopped pane"
submitted() { plain | grep -q '^❯ : Firstmate instruction waiting'; }
wait_for 20 submitted || fail "the continue doorbell was not submitted: $(plain | tail -n 8)"
wait_for 120 stopped || fail "the resubmitted turn did not stop on the 529 again: $(plain | tail -n 8)"

printf 'ok - claude %s: a 529 stop is recognized by its error line (%s) and by its composer placeholder, the composer reads empty, and the continue doorbell is submitted\n' \
  "$VERSION" "${err%%.*}"
