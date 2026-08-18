#!/usr/bin/env bash
# Behavior tests for the durable Lavish review lifecycle.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lavish-tests)
HOME_DIR="$TMP_ROOT/home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state"

cat > "$FAKEBIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
state=${FM_FAKE_LAVISH_STATE:?}
case "${1:-}" in
  '')
    if [ -f "$state/session" ]; then
      artifact=$(cat "$state/session")
      if [ ! -e "$artifact.refuses-input" ]; then
        real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); print "$p\n" if defined $p' "$artifact")
        token=$(printf '%s' "$real" | shasum -a 256 | awk '{print substr($1, 1, 16)}')
        printf 'sessions[1]{file,status,url,pending_prompts}:\n'
        printf '  %s,open,"http://127.0.0.1:4387/session/%s",0\n' "$artifact" "$token"
      fi
    fi
    ;;
  end)
    [ -f "${2:-}" ] || exit 1
    : > "$2.refuses-input"
    rm -f "$state/session"
    ;;
  poll)
    while [ ! -e "${2:?}.refuses-input" ]; do sleep 0.05; done
    printf 'session:\n  status: ended\n'
    ;;
  *)
    [ -f "$1" ] || exit 1
    printf '%s\n' "$1" > "$state/session"
    ;;
esac
SH
chmod +x "$FAKEBIN/lavish-axi"

ARTIFACT="$TMP_ROOT/disposable/review.html"
mkdir -p "${ARTIFACT%/*}" "$TMP_ROOT/lavish-state"
printf '<h1>review</h1>\n' > "$ARTIFACT"
export FM_FAKE_LAVISH_STATE="$TMP_ROOT/lavish-state"

out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-lavish.sh" open task-42 "$ARTIFACT") \
  || fail "open did not establish a live listener"
assert_contains "$out" 'listening: lavish-' "open proves its durable surface is being heard"
durable=$(printf '%s\n' "$out" | awk '/^artifact:/ {print $2}')
assert_present "$durable" "open did not preserve the review artifact under the task directory"
rm -f -- "$ARTIFACT"
assert_present "$durable" "removing the disposable source also removed the review artifact"

out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-lavish.sh" check) \
  || fail "check reported a live listener unheard"
assert_contains "$out" 'heard    http://127.0.0.1:4387/session/' "check truthfully reports the open session as heard"

PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-lavish.sh" end-task task-42 >/dev/null \
  || fail "end-task could not end the durable review"
assert_present "$durable.refuses-input" \
  "cleanup left a live-looking review able to accept captain input"
out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-lavish.sh" check)
[ -z "$out" ] || fail "ended review remained visible as a live session: $out"
pass "review cleanup preserves the artifact and visibly refuses further input"
