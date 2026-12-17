#!/usr/bin/env bash
# Re-record a local-only ship task's ready head after the worker rebased its
# branch onto its moved landing branch (the task's recorded base branch, else
# the default branch), so bin/fm-merge-local.sh can land the
# rebased head of the same task. The first accepted done report latches
# local_done_head= (bin/fm-dod-lib.sh), and a later done report never changes
# it; this explicit firstmate command is the only path that does.
#
# It replaces local_done_head= with <head commit> only when all of these hold:
#   - the task is a local-only ship with a valid recorded done head;
#   - <head commit> is a full commit id and is the current tip of the task's
#     recorded ship branch in the project checkout;
#   - the recorded head is not an ancestor of <head commit> (commits added on
#     top are revised work, which still needs a new task/approval record);
#   - the current tip of the landing branch is an ancestor of <head commit>,
#     so the head is a clean fast-forward onto it.
# The same head again is a no-op. Each re-record appends one
# `local_done_rerecord=<epoch> <old head> <new head>` line to the task
# metadata and removes the task's verdict pass and refusal records, which
# named the old head. It never touches the captain hold: a still-held task
# stays held, and bin/fm-merge-local.sh still refuses it until approval is
# recorded. A --require-verdict task's landing runs the check on the new head.
# Content equivalence with the old head is not proven: with yolo off, the
# captain approves landing the re-recorded head as for any local-only landing.
# Takes the task's control lock, then its meta lock, as the landing does.
# tests/fm-merge-local.test.sh covers re-record, refusals, and landing.
# Usage: fm-rerecord-local-head.sh <task-id> <head commit>
set -eu

usage() {
  # The whole leading comment block, ending at the first non-comment line.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"

if [ "$#" -ne 2 ] || ! fm_pr_task_id_valid "$1"; then
  echo "usage: fm-rerecord-local-head.sh <task-id> <head commit>" >&2
  exit 2
fi
ID=$1
NEW=$2
case "$NEW" in ''|*[!0-9a-f]*) echo "error: head must be a full lowercase commit id" >&2; exit 2 ;; esac
case ${#NEW} in 40|64) ;; *) echo "error: head must be a full lowercase commit id" >&2; exit 2 ;; esac
# Changing what a landing lands is MAIN-owned, like the landing itself.
fm_lease_forbid_branch "local-only head re-record (fm-rerecord-local-head)"

META="$STATE/$ID.meta"
fm_backlog_record_present "$META" "task record" "$STATE" || { echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }

CONTROL_LOCK=
META_LOCK=
TMP=
cleanup() {
  [ -z "$TMP" ] || rm -f -- "$TMP"
  [ -z "$META_LOCK" ] || fm_lock_release "$META_LOCK" || true
  [ -z "$CONTROL_LOCK" ] || fm_lock_release "$CONTROL_LOCK" || true
}
trap cleanup EXIT
CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$CONTROL_LOCK"
META_LOCK=$(fm_meta_lock_path "$META")
fm_lock_acquire_wait "$META_LOCK"
fm_backlog_record_present "$META" "task record" "$STATE" || { echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }

[ "$(fm_dod_meta_value "$META" kind)" = ship ] && [ "$(fm_dod_meta_value "$META" mode)" = local-only ] \
  || { echo "error: task $ID is not a local-only ship task" >&2; exit 1; }
OLD=$(fm_dod_local_done_head "$META") || {
  echo "error: task $ID has no valid recorded done head; its first head is recorded when its done report is accepted" >&2
  exit 1
}
if [ "$OLD" = "$NEW" ]; then
  echo "task $ID already records $NEW"
  exit 0
fi
PROJ=$(fm_dod_meta_value "$META" project)
BRANCH=$(fm_dod_meta_value "$META" branch)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
TIP=$(git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}" 2>/dev/null || true)
[ "$TIP" = "$NEW" ] || {
  echo "error: branch $BRANCH is at ${TIP:-nothing}, not $NEW; refusing" >&2
  exit 1
}
if git -C "$PROJ" merge-base --is-ancestor "$OLD" "$NEW" 2>/dev/null; then
  echo "error: $NEW builds on the recorded head $OLD, which is revised work, not a rebase; it needs a new task/approval record" >&2
  exit 1
fi
BASE=$(fm_dod_local_base_commit "$PROJ" "$META") || { echo "error: cannot resolve the landing branch of $PROJ" >&2; exit 1; }
git -C "$PROJ" merge-base --is-ancestor "$BASE" "$NEW" || {
  echo "error: $NEW is not a fast-forward of the landing branch tip $BASE; rebase onto it first" >&2
  exit 1
}

TMP=$(mktemp "$STATE/.local-done-$ID.XXXXXX")
awk -v new="$NEW" -F= '$1 == "local_done_head" { print "local_done_head=" new; next } { print }' "$META" > "$TMP"
printf 'local_done_rerecord=%s %s %s\n' "$(date +%s)" "$OLD" "$NEW" >> "$TMP"
fm_backlog_record_publish "$TMP" "$META" 'local readiness metadata' "$STATE" \
  || { echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2; exit 1; }
TMP=
rm -f -- "$STATE/$ID.verdict-passed" "$STATE/$ID.verdict-refused"
echo "task $ID ready head re-recorded: $OLD -> $NEW"
