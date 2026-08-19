#!/usr/bin/env bash
# fm-derived-data-lib.sh - reclaim the Xcode build cache a task worktree created.
#
# Sourced by bin/fm-teardown.sh. This file is the single owner of the build-cache
# reclaim contract: which directories are eligible, the fence that decides that,
# and what is reported.
#
# WHY
#   Xcode keys DerivedData by workspace PATH, not by project identity, and never
#   removes it. A pooled task worktree therefore leaves a full build cache behind
#   forever when it is returned (observed 2026-08-16: five Valletto-* DerivedData
#   directories totalling 69 GB, three of them belonging to finished tasks; the
#   disk reached 98% and one task failed mid-build). The same keying means a
#   RECYCLED pool slot inherits the previous task's cache, so leaving it behind is
#   also a stale-artifact hazard, not only wasted bytes.
#
# THE FENCE
#   Only what THIS LANE created is ever removed. A cache is reclaimed only when
#   every one of these holds; any failure, any unreadable input, and any doubt
#   KEEPS the cache:
#     1. The entry is a direct child directory of the DerivedData root and is not
#        a symlink, which is the whole containment rule: a non-symlink direct
#        child cannot resolve anywhere but inside that root.
#     2. Its name does not end in .noindex. ModuleCache.noindex,
#        SymbolCache.noindex, SDKStatCaches.noindex, and CompilationCache.noindex
#        are shared by every lane and by the captain's own Xcode.
#     3. Its info.plist is a readable regular file (not a symlink) and `plutil`
#        reports an absolute WorkspacePath. That plist is the only accepted link
#        from a cache directory back to a worktree - the directory-name hash is
#        never parsed or guessed.
#     4. That WorkspacePath resolves inside the worktree recorded for the task
#        being torn down. Nothing outside that worktree can match, which is what
#        keeps the captain's own checkouts, this home's read-only project clones,
#        and every other lane's worktree out of reach.
#     5. No OTHER task meta in this home's state directory records the same
#        worktree, so a cache belonging to a still-live task is never removed.
#     6. The recorded worktree itself is absolute, is not the firstmate home, the
#        project clone, or the filesystem/user root, and is not an ancestor of the
#        home or the clone.
#
#   ~/.gradle, ~/.konan, and every other shared cache are out of scope by
#   construction: this only ever looks at direct children of the DerivedData root.
#   Explicit Xcode output is limited to direct `ios-*` children of `.build/` in
#   the recorded worktree.  This is the lane convention exported by fm-spawn;
#   an entry is kept if it is a symlink, cannot be canonicalised, escapes the
#   worktree, or contains a tracked file.
#
# WHEN
#   bin/fm-teardown.sh calls this only after EVERY refusal that can still abort
#   that teardown has passed - the landed-work, scout-report, public-reply and
#   discard-approval gates, the worktree safety check, the Herdr presentation
#   preflight, and the Orca recorded-path match - and before the worktree is
#   returned to the pool, while this task still exclusively owns that path so no
#   freshly leased lane can be building there. A teardown that refuses never
#   reaches this call and therefore reclaims nothing; because the reclaim is
#   idempotent, a rerun that gets past the refusal reclaims normally.
#
# REPORTING
#   Silent when nothing is reclaimed. One stdout line naming the directories and
#   the total when something is. A warning on stderr for anything unexpected: a
#   matched entry that is a symlink or escapes the root, a failed removal, or
#   `plutil` missing while candidates exist.
#
# CONFIGURATION
#   FM_DERIVED_DATA_ROOT overrides the DerivedData root (default
#   ~/Library/Developer/Xcode/DerivedData). A root that does not exist - every
#   non-macOS host, and any host without Xcode - is a silent no-op.

# Absolute DerivedData root for this host, honoring the override.
fm_dd_root() {
  if [ -n "${FM_DERIVED_DATA_ROOT:-}" ]; then
    printf '%s\n' "$FM_DERIVED_DATA_ROOT"
    return 0
  fi
  [ -n "${HOME:-}" ] || return 1
  printf '%s/Library/Developer/Xcode/DerivedData\n' "$HOME"
}

# Canonical path of an existing directory.
fm_dd_canonical_dir() {
  local dir=$1
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || return 1
  ( CDPATH='' cd -- "$dir" 2>/dev/null && pwd -P )
}

# Canonical path of any existing filesystem entry (directory or not).
fm_dd_canonical_path() {
  local target=$1 parent
  [ -n "$target" ] || return 1
  [ -e "$target" ] || return 1
  if [ -d "$target" ]; then
    fm_dd_canonical_dir "$target"
    return
  fi
  parent=$(fm_dd_canonical_dir "$(dirname -- "$target")") || return 1
  printf '%s/%s\n' "${parent%/}" "$(basename -- "$target")"
}

# True when <path> is <ancestor> itself or lives underneath it.
fm_dd_path_under() {
  local ancestor=${1%/} path=${2%/}
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" = "$path" ] && return 0
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

# True when <path> is strictly above <descendant>.
fm_dd_is_ancestor_of() {
  local ancestor=${1%/} descendant=${2%/}
  [ -n "$ancestor" ] || return 1
  [ -n "$descendant" ] || return 1
  [ "$ancestor" = "$descendant" ] && return 1
  fm_dd_path_under "$ancestor" "$descendant"
}

# Fence rule 6: the recorded worktree must be a plausible disposable task
# worktree, never the home, the project clone, or a root above either.
fm_dd_worktree_is_eligible() {  # <wt-raw> <wt-real> <home> <project>
  local raw=$1 real=$2 home=$3 proj=$4 candidate protected home_real proj_real
  case "$raw" in /*) ;; *) return 1 ;; esac
  home_real=$(fm_dd_canonical_dir "$home" 2>/dev/null || true)
  proj_real=$(fm_dd_canonical_dir "$proj" 2>/dev/null || true)
  for candidate in "$raw" "$real"; do
    [ -n "$candidate" ] || continue
    case "${candidate%/}" in
      ""|/) return 1 ;;
    esac
    [ "${candidate%/}" = "${HOME:-}" ] && return 1
    for protected in "$home" "$home_real" "$proj" "$proj_real"; do
      [ -n "$protected" ] || continue
      [ "${candidate%/}" = "${protected%/}" ] && return 1
      fm_dd_is_ancestor_of "$candidate" "$protected" && return 1
    done
  done
  return 0
}

# Fence rule 5: another task in this home still records the same worktree.
fm_dd_worktree_has_other_task() {  # <state-dir> <task-id> <wt-raw> <wt-real>
  local state=$1 id=$2 raw=$3 real=$4 meta other other_real
  [ -d "$state" ] || return 1
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(basename -- "$meta")" = "$id.meta" ] && continue
    other=$(grep '^worktree=' "$meta" 2>/dev/null | head -1 | cut -d= -f2-)
    [ -n "$other" ] || continue
    if [ "${other%/}" = "${raw%/}" ] || { [ -n "$real" ] && [ "${other%/}" = "${real%/}" ]; }; then
      return 0
    fi
    other_real=$(fm_dd_canonical_dir "$other" 2>/dev/null || true)
    if [ -n "$other_real" ] && [ -n "$real" ] && [ "$other_real" = "$real" ]; then
      return 0
    fi
  done
  return 1
}

# Fence rule 4: the workspace this cache was built from lives in the worktree.
# An unresolvable path simply fails to match, which keeps the cache.
fm_dd_workspace_in_worktree() {  # <workspace> <wt-raw> <wt-real>
  local ws=$1 raw=$2 real=$3 ws_real
  case "$ws" in
    /*) ;;
    *) return 1 ;;
  esac
  ws_real=$(fm_dd_canonical_path "$ws" 2>/dev/null || true)
  if [ -n "$ws_real" ]; then
    # The workspace exists, so where it RESOLVES is the only honest spelling of
    # it, and the raw string never gets to rescue a match the resolved path
    # rejects. A `..` climb out of the lane and an in-worktree symlink pointing
    # outside it both start with the worktree lexically and both belong to
    # somebody else; only this comparison keeps them out of reach.
    [ -n "$real" ] && fm_dd_path_under "$real" "$ws_real" && return 0
    fm_dd_path_under "$raw" "$ws_real" && return 0
    return 1
  fi
  # Nothing resolved, so the raw string is all there is. A relative component
  # cannot be compared safely against anything, so it fails toward keeping.
  case "/$ws/" in
    */../*|*/./*) return 1 ;;
  esac
  fm_dd_path_under "$raw" "$ws" && return 0
  [ -n "$real" ] && fm_dd_path_under "$real" "$ws" && return 0
  return 1
}

# Human-readable size from a kilobyte count.
fm_dd_human_kb() {
  local kb=$1
  case "$kb" in
    ''|*[!0-9]*) printf 'unknown size'; return 0 ;;
  esac
  if [ "$kb" -ge 1048576 ]; then
    awk -v k="$kb" 'BEGIN { printf "%.1f GB", k / 1048576 }'
  elif [ "$kb" -ge 1024 ]; then
    awk -v k="$kb" 'BEGIN { printf "%.1f MB", k / 1024 }'
  else
    printf '%s KB' "$kb"
  fi
}

# Size of a directory in kilobytes, or empty when it cannot be measured.
fm_dd_size_kb() {
  local dir=$1 out
  out=$(du -sk -- "$dir" 2>/dev/null | awk 'NR == 1 { print $1 }') || return 1
  case "$out" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$out"
}

# Reclaim every DerivedData directory this task's worktree created.
# Never fails the caller: teardown must not be blocked by a cache that could not
# be measured or removed, and every failure path keeps the cache.
fm_dd_reclaim_for_task() {  # <task-id> <worktree> <state-dir> <home> <project>
  local id=$1 wt=$2 state=$3 home=$4 proj=$5
  local root wt_real entry name plist ws size_kb explicit_root explicit_real entry_real rel
  local total_kb=0 measured=1 saw_plist=0 plutil_missing=0
  local reclaimed=()

  root=$(fm_dd_root) || root=/dev/null
  [ -d "$root" ] || root=/dev/null
  [ -n "$wt" ] || return 0
  wt_real=$(fm_dd_canonical_dir "$wt" 2>/dev/null || true)
  fm_dd_worktree_is_eligible "$wt" "$wt_real" "$home" "$proj" || return 0
  fm_dd_worktree_has_other_task "$state" "$id" "$wt" "$wt_real" && return 0

  for entry in "$root"/*; do
    [ -d "$entry" ] || continue
    name=$(basename -- "$entry")
    case "$name" in
      *.noindex) continue ;;
    esac
    plist="$entry/info.plist"
    [ -f "$plist" ] || continue
    [ -L "$plist" ] && continue
    saw_plist=1
    if ! command -v plutil >/dev/null 2>&1; then
      plutil_missing=1
      continue
    fi
    ws=$(plutil -extract WorkspacePath raw -- "$plist" 2>/dev/null) || continue
    [ -n "$ws" ] || continue
    fm_dd_workspace_in_worktree "$ws" "$wt" "$wt_real" || continue

    # A direct child of the root that is not itself a symlink cannot resolve
    # anywhere but inside that root, so this one test is the whole containment
    # rule - nothing outside the DerivedData root is ever removable.
    if [ -L "$entry" ]; then
      echo "warning: build cache $name for $id is a symlink; keeping it" >&2
      continue
    fi
    if size_kb=$(fm_dd_size_kb "$entry"); then
      total_kb=$((total_kb + size_kb))
    else
      measured=0
    fi
    if rm -rf -- "$entry"; then
      reclaimed+=("$name")
    else
      echo "warning: could not remove build cache $entry for $id" >&2
    fi
  done

  # xcodebuild -derivedDataPath does not create an entry in Xcode's global
  # DerivedData root.  The worktree-local lane is therefore reclaimed directly.
  # Canonicalise every boundary before removal and never use rm on a symlink.
  explicit_root="$wt/.build"
  if [ -e "$explicit_root" ] || [ -L "$explicit_root" ]; then
    explicit_real=$(fm_dd_canonical_dir "$explicit_root" 2>/dev/null || true)
    if [ -z "$wt_real" ] || [ -z "$explicit_real" ] \
       || ! fm_dd_path_under "$wt_real" "$explicit_real"; then
      echo "warning: task build output for $id cannot be canonicalised safely; keeping it" >&2
    elif [ -L "$explicit_root" ]; then
      echo "warning: task build output root for $id is a symlink; keeping it" >&2
    else
      for entry in "$explicit_root"/ios-*; do
        [ -d "$entry" ] || continue
        name=$(basename -- "$entry")
        if [ -L "$entry" ]; then
          echo "warning: task build output $name for $id is a symlink; keeping it" >&2
          continue
        fi
        entry_real=$(fm_dd_canonical_dir "$entry" 2>/dev/null || true)
        if [ -z "$entry_real" ] || ! fm_dd_path_under "$explicit_real" "$entry_real"; then
          echo "warning: task build output $name for $id cannot be canonicalised safely; keeping it" >&2
          continue
        fi
        rel=${entry_real#"$wt_real"/}
        if [ "$rel" = "$entry_real" ] || git -C "$wt_real" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
          echo "warning: task build output $name for $id contains tracked files; keeping it" >&2
          continue
        fi
        if size_kb=$(fm_dd_size_kb "$entry"); then
          total_kb=$((total_kb + size_kb))
        else
          measured=0
        fi
        if rm -rf -- "$entry"; then
          reclaimed+=("$rel")
        else
          echo "warning: could not remove task build output $entry for $id" >&2
        fi
      done
    fi
  fi

  if [ "$plutil_missing" = 1 ] && [ "$saw_plist" = 1 ]; then
    echo "warning: plutil is unavailable; keeping every Xcode build cache for $id" >&2
  fi
  if [ "${#reclaimed[@]}" -gt 0 ]; then
    if [ "$measured" = 1 ]; then
      printf 'teardown %s: reclaimed %s bytes (%s) of Xcode build output (%s)\n' \
        "$id" "$((total_kb * 1024))" "$(fm_dd_human_kb "$total_kb")" "${reclaimed[*]}"
    else
      printf 'teardown %s: reclaimed Xcode build cache, size partly unmeasured (%s)\n' \
        "$id" "${reclaimed[*]}"
    fi
  else
    printf 'teardown %s: reclaimed 0 bytes of Xcode build output\n' "$id"
  fi
  return 0
}
