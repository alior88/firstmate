#!/usr/bin/env bash
# Behavior tests for the durable Lavish review lifecycle.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lavish-tests)
REAL_HOME="$TMP_ROOT/home"
# FM_HOME reaches its data through a symlink, exactly as it does under a macOS
# temp dir or a symlinked project checkout: the path fm-lavish opens is NOT the
# canonical path lavish-axi lists back.
HOME_DIR="$TMP_ROOT/home-link"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
mkdir -p "$REAL_HOME/data" "$REAL_HOME/state"
ln -s "$REAL_HOME" "$HOME_DIR"

# Arming a source starts a detached runner that outlives this shell, so every
# source this suite registers is retired even when an assertion aborts early.
lavish_teardown() {
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap lavish_teardown EXIT

cat > "$FAKEBIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
set -eu
state=${FM_FAKE_LAVISH_STATE:?}
mkdir -p "$state"
# The real CLI keys a session on the REALPATH of the artifact and lists that
# canonical path back, not the path the caller opened.
session_key() {  # <artifact>: prints "<realpath><TAB><token>"
  local real
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1") || return 1
  if command -v shasum >/dev/null 2>&1; then
    printf '%s\t%s\n' "$real" "$(printf '%s' "$real" | shasum -a 256 | awk '{print substr($1, 1, 16)}')"
  else
    printf '%s\t%s\n' "$real" "$(printf '%s' "$real" | sha256sum | awk '{print substr($1, 1, 16)}')"
  fi
}
case "${1:-}" in
  '')
    rows=$(
      for f in "$state"/session.*; do
        if [ ! -e "$f" ]; then continue; fi
        artifact=$(cat "$f")
        if [ -e "$artifact.refuses-input" ]; then continue; fi
        info=$(session_key "$artifact") || continue
        printf '  %s,open,"http://127.0.0.1:4387/session/%s",0\n' "${info%%$'\t'*}" "${info##*$'\t'}"
      done
    )
    if [ -n "$rows" ]; then
      printf 'sessions[%s]{file,status,url,pending_prompts}:\n' "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')"
      printf '%s\n' "$rows"
    fi
    ;;
  end)
    [ -f "${2:-}" ] || exit 1
    : > "$2.refuses-input"
    info=$(session_key "$2") || exit 1
    rm -f "$state/session.${info##*$'\t'}"
    ;;
  poll)
    while [ ! -e "${2:?}.refuses-input" ]; do sleep 0.05; done
    printf 'session:\n  status: ended\n'
    ;;
  *)
    [ -f "$1" ] || exit 1
    info=$(session_key "$1") || exit 1
    printf '%s\n' "$1" > "$state/session.${info##*$'\t'}"
    ;;
esac
SH
chmod +x "$FAKEBIN/lavish-axi"

ARTIFACT="$TMP_ROOT/disposable/review.html"
NOTES="$TMP_ROOT/disposable/notes.htm"
mkdir -p "${ARTIFACT%/*}" "$TMP_ROOT/lavish-state"
printf '<h1>review</h1>\n' > "$ARTIFACT"
export FM_FAKE_LAVISH_STATE="$TMP_ROOT/lavish-state"

lavish() { PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" "$ROOT/bin/fm-lavish.sh" "$@"; }
field() { printf '%s\n' "$1" | awk -v k="$2:" '$1 == k {print $2}' | head -1; }

out=$(lavish open task-42 "$ARTIFACT") || fail "open did not establish a live listener"
assert_contains "$out" 'listening: lavish-' "open proves its durable surface is being heard"
assert_contains "$out" 'url: http://' "open reports the captain-visible review URL"
durable=$(field "$out" artifact)
url=$(field "$out" url)
sid=$(field "$out" listening)
assert_present "$durable" "open did not preserve the review artifact under the task directory"

# A follow-up edit must land on the SAME surface: same durable file, same URL,
# same listener, so the captain's open page and conversation survive the edit.
printf '<h1>review v2</h1>\n' > "$ARTIFACT"
out2=$(lavish open task-42 "$ARTIFACT") || fail "re-opening an edited review lost its listener"
[ "$(field "$out2" artifact)" = "$durable" ] || fail "an edited review moved its durable artifact path"
[ "$(field "$out2" url)" = "$url" ] || fail "an edited review moved the captain's review URL"
[ "$(field "$out2" listening)" = "$sid" ] || fail "an edited review moved its listener identity"
grep -q 'review v2' "$durable" || fail "re-open did not refresh the durable artifact Lavish live-reloads"

rm -f -- "$ARTIFACT"
assert_present "$durable" "removing the disposable source also removed the review artifact"

# lavish-axi serves .htm too, and cleanup must not decide by extension.
printf '<h1>notes</h1>\n' > "$NOTES"
out3=$(lavish open task-42 "$NOTES") || fail "open did not establish a live listener for a .htm review"
durable_notes=$(field "$out3" artifact)
assert_present "$durable_notes" "open did not preserve the .htm review under the task directory"

out=$(lavish check) || fail "check reported a live listener unheard"
assert_contains "$out" "heard    $url" "check truthfully reports the open session as heard"
[ "$(printf '%s\n' "$out" | grep -c '^heard ')" -eq 2 ] \
  || fail "check did not report both open reviews as heard: $out"

lavish end-task task-42 >/dev/null || fail "end-task could not end the durable review"
assert_present "$durable.refuses-input" \
  "cleanup left a live-looking review able to accept captain input"
assert_present "$durable_notes.refuses-input" \
  "cleanup left the .htm review able to accept captain input"
out=$(lavish check)
[ -z "$out" ] || fail "ended review remained visible as a live session: $out"
pass "review cleanup preserves the artifact and visibly refuses further input"
