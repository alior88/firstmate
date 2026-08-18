#!/usr/bin/env bash
# Own the durable lifecycle of every Lavish review surface.
#
# Usage:
#   fm-lavish.sh open <task-id> <artifact.html>
#   fm-lavish.sh end-task <task-id>
#   fm-lavish.sh check
#   fm-lavish.sh sweep
#
# open copies the artifact into data/<task-id>/ before opening it and refuses
# success unless its process-event listener is live.
# end-task ends every task-owned live Lavish session before teardown can remove
# its worktree, then retires its listener.
# check prints one line per open session and distinguishes heard from unheard.
# sweep reconciles registered listeners, then runs check.
#
# A review page must never be backed by a disposable task worktree.
# `lavish-axi end` is the supported visible disconnection behavior: it makes
# the page refuse further input, and reopening needs an explicit --reopen.
set -euo pipefail

FM_HOME="${FM_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export FM_HOME
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

die() { printf 'fm-lavish: %s\n' "$*" >&2; exit 1; }

task_id_valid() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# Copy an artifact into the only durable task-owned location before opening it.
# The durable name is derived from the artifact name alone, so it is STABLE
# across edits: Lavish keys a session, its URL and its conversation on this
# path, and its live reload watches this path. A follow-up edit must therefore
# refresh this same file - a per-content path would publish a second review
# surface and leave the one the captain already has open unheard. The name is
# still never a caller-provided relative path under data/.
durable_artifact() {  # <task-id> <artifact>
  local id=$1 artifact=$2 name dir target tmp
  task_id_valid "$id" || die "invalid task id: $id"
  [ -f "$artifact" ] && [ ! -L "$artifact" ] || die "no regular artifact: $artifact"
  name=${artifact##*/}
  case "$name" in ''|*[^A-Za-z0-9._-]*) die "artifact name is unsafe: $name" ;; esac
  dir="$DATA/$id"
  mkdir -p -- "$dir" || die "cannot create durable task directory: $dir"
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "durable task directory is unsafe: $dir"
  target="$dir/lavish-$name"
  if [ -e "$target" ] || [ -L "$target" ]; then
    [ -f "$target" ] && [ ! -L "$target" ] || die "durable artifact path is unsafe: $target"
  fi
  if ! cmp -s -- "$artifact" "$target" 2>/dev/null; then
    tmp=$(umask 077; mktemp "$dir/.lavish.XXXXXX") || die "cannot stage durable artifact"
    if ! cp -- "$artifact" "$tmp" || ! mv -f -- "$tmp" "$target"; then
      rm -f -- "$tmp"
      die "cannot preserve review artifact in $dir"
    fi
  fi
  printf '%s\n' "$target"
}

# Print the source id for an artifact, or nothing.
source_id_for() {
  local artifact=$1 out
  # Never `exit` from awk here: it SIGPIPEs the producer, and pipefail plus
  # errexit used to make check silently report no sessions in the success case.
  out="$("$BIN/fm-procevent-lavish.sh" arm "$artifact" 2>/dev/null || true)"
  printf '%s\n' "$out" | awk '/^armed:/ {print $2}' | head -1
}

# Print the URL of every session lavish-axi currently lists. The URL is read
# from the listed `url` field rather than matched against a loopback literal:
# the served host is configurable, and a host assumption here would make check
# report an unheard review as no session at all.
session_urls() {
  local out
  out="$(lavish-axi 2>/dev/null || true)"
  printf '%s\n' "$out" | awk '
    /^sessions\[[0-9]+\][{]/ { in_s = 1; next }
    in_s && $0 !~ /^[[:space:]]/ { in_s = 0 }
    in_s && match($0, /"[A-Za-z][A-Za-z0-9+.-]*:\/\/[^"]*\/session\/[0-9a-f]+"/) {
      print substr($0, RSTART + 1, RLENGTH - 2)
    }
  ' | sort -u
}

owner_of() {
  local sid=$1 out
  out="$("$BIN/fm-procevent.sh" list 2>/dev/null || true)"
  printf '%s\n' "$out" | awk -v s="$sid" '$1 == s {print $3}' | head -1
}

cmd_open() {
  local id=${1:-} artifact=${2:-} durable url sid owner tries=0
  [ "$#" -eq 2 ] || die "usage: fm-lavish.sh open <task-id> <artifact.html>"
  durable=$(durable_artifact "$id" "$artifact")
  lavish-axi "$durable" >/dev/null 2>&1 || lavish-axi "$durable" --reopen >/dev/null 2>&1 || true
  sid="$(source_id_for "$durable")"
  [ -n "$sid" ] || die "could not register a listener for $durable"
  # Both the source id and the session token are the digest of the artifact's
  # CANONICAL path, so the session is found by token. Matching the durable path
  # against the listing instead compares an uncanonicalized path, as a regex,
  # with the realpath lavish-axi prints.
  url="$(session_urls | grep -F "/session/${sid#lavish-}" | head -1 || true)"
  "$BIN/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
  while [ "$tries" -lt 5 ]; do
    owner="$(owner_of "$sid")"
    [ "$owner" = live ] && break
    sleep 1
    "$BIN/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
    tries=$((tries + 1))
  done
  if [ "${owner:-}" != live ]; then
    printf 'fm-lavish: NOT LISTENING - %s registered as %s but never started (owner=%s)\n' \
      "$durable" "$sid" "${owner:-none}" >&2
    printf 'fm-lavish: do not tell the captain this surface is being watched.\n' >&2
    exit 1
  fi
  printf 'artifact: %s\n' "$durable"
  printf 'listening: %s\n' "$sid"
  if [ -n "$url" ]; then
    printf 'url: %s\n' "$url"
  fi
  return 0
}

cmd_end_task() {
  local id=${1:-} dir artifact sid ended=0
  [ "$#" -eq 1 ] || die "usage: fm-lavish.sh end-task <task-id>"
  task_id_valid "$id" || die "invalid task id: $id"
  dir="$DATA/$id"
  [ -e "$dir" ] || return 0
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "durable task directory is unsafe: $dir"
  # Every durable review open writes carries the lavish- prefix, whatever its
  # extension or case; an extension-shaped glob would leave a live page armed
  # and accepting input after its worktree and listener are gone.
  for artifact in "$dir"/lavish-*; do
    [ -e "$artifact" ] || continue
    [ -f "$artifact" ] && [ ! -L "$artifact" ] || die "durable artifact path is unsafe: $artifact"
    lavish-axi end "$artifact" >/dev/null || die "could not end review session for task $id: $artifact"
    sid="$("$BIN/fm-procevent-lavish.sh" source-id "$artifact")" || die "could not identify review source: $artifact"
    "$BIN/fm-procevent.sh" retire "$sid" >/dev/null || die "could not retire review listener for task $id: $artifact"
    printf 'ended: %s\n' "$artifact"
    ended=$((ended + 1))
  done
  [ "$ended" -eq 0 ] || printf 'ended-task: %s (%s review(s))\n' "$id" "$ended"
}

cmd_check() {
  local any_unheard=0 url sid owner token
  while IFS= read -r url; do
    token="${url##*/}"
    sid="lavish-$token"
    owner="$(owner_of "$sid")"
    if [ "$owner" = live ]; then
      printf 'heard    %s\n' "$url"
    else
      printf 'UNHEARD  %s  (owner=%s)\n' "$url" "${owner:-none}"
      any_unheard=1
    fi
  done < <(session_urls)
  return "$any_unheard"
}

cmd_sweep() {
  "$BIN/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
  cmd_check
}

case "${1:-}" in
  open) shift; cmd_open "$@" ;;
  end-task) shift; cmd_end_task "$@" ;;
  check) shift; cmd_check ;;
  sweep) shift; cmd_sweep ;;
  *) die "usage: fm-lavish.sh {open <task-id> <artifact.html>|end-task <task-id>|check|sweep}" ;;
esac
