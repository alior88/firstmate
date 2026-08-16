# Teardown build-cache reclaim verification

Audience: maintainer verification.

This record supports two active guarantees for the Xcode build-cache reclaim in
[`bin/fm-derived-data-lib.sh`](../../bin/fm-derived-data-lib.sh):

1. A DerivedData directory's own `info.plist` reliably names the workspace it was built from on the installed Xcode, so the reclaim never has to guess a worktree from the directory-name hash.
2. The fence holds against this machine's real DerivedData: nothing outside the torn-down worktree is matched, and a recorded worktree that is itself a protected checkout matches nothing at all.

That library's header owns the fence itself, and [`docs/configuration.md`](../configuration.md) owns the operator-facing contract and `FM_DERIVED_DATA_ROOT`.

## Environment

Recorded 2026-08-16 on macOS 26.4 (Darwin 25.4.0, arm64) with GNU bash 3.2.57, Xcode 26.6 (build 17F113), and ShellCheck 0.11.0 (the version `bin/fm-lint.sh` pins).
`plutil` is the one shipped with that macOS.

## The workspace mapping is real, not assumed

Xcode's own unmodified `info.plist`, read with the command the reclaim uses:

```sh
plutil -extract WorkspacePath raw \
  "$HOME/Library/Developer/Xcode/DerivedData/Valletto-dvtgqvlxahwwvvdokugiwunpllch/info.plist"
```

```
/Users/adamlior/Projects/Valletto/ios/Valletto.xcworkspace
```

## The fence holds against the machine's real DerivedData

Both runs below use a copy of the library whose `rm -rf` is replaced by a `WOULD-REMOVE:` print, so the check itself can delete nothing.
The real root held seven entries at the time, including a 19 GB `Valletto-*` cache belonging to the captain's own working copy.

Recorded worktree unrelated to every cached workspace:

```sh
fm_dd_reclaim_for_task probe /tmp/dd-v2/wt /tmp/dd-v2/state /tmp/dd-v2/home /tmp/dd-v2/proj
```

```
(exit 0)
```

No output at all: nothing matched, nothing was reported, and the captain's 19 GB cache was never a candidate.

The same run with the recorded worktree spoofed to the captain's own checkout - the corrupted-metadata case - also matches nothing, because the eligibility rule refuses a worktree that is the project clone itself.
That rule now has a portable regression too, so this machine-specific run is no longer the only thing covering it.

## The positive control uses a real Xcode plist

The same unmodified `info.plist`, copied verbatim into a fake root whose recorded worktree IS that workspace's parent, must match:

```sh
FM_DERIVED_DATA_ROOT=/tmp/dd-v2/fakeroot \
  fm_dd_reclaim_for_task probe /Users/adamlior/Projects/Valletto /tmp/dd-v2/state /tmp/dd-v2/home /tmp/dd-v2/other
```

```
WOULD-REMOVE: /tmp/dd-v2/fakeroot/Valletto-realplist
teardown probe: reclaimed 4 KB of Xcode build cache (Valletto-realplist)
```

So the two runs above prove the fence and not merely an inert code path.

## Portable regressions

```sh
bash tests/fm-teardown.test.sh
```

```
ok - teardown reclaims the build cache the torn-down worktree created
ok - teardown never reclaims a build cache belonging to another live worktree
ok - teardown keeps a build cache while another live task still records that worktree
ok - teardown never matches a build cache built outside the torn-down worktree
ok - teardown never reclaims a cache shared across lanes, even one claiming this worktree
ok - a refused teardown reclaims nothing, and the same cache is reclaimed once it does not refuse
ok - the reclaim keeps every build cache when plutil is unavailable
ok - the reclaim keeps a build cache whose workspace metadata cannot be read
ok - the reclaim keeps a symlinked build-cache entry, in or out of the root, and says so
ok - the reclaim is a silent no-op on a host with no DerivedData root
ok - a teardown refused at the herdr preflight keeps the build cache, and a rerun past it reclaims the same cache
ok - the reclaim never matches a workspace that only lexically starts with the worktree
ok - the reclaim refuses a recorded worktree that is the home, the project clone, or an ancestor of either
```

Those cases pin the fence with fixtures, and they run everywhere.
The last three were added after review, and each was mutation-checked: restoring the raw-string workspace comparison, deleting the `fm_dd_worktree_is_eligible` call, and moving the reclaim back above the Herdr preflight each turn exactly one of them red.
This record is what covers the parts a fixture cannot: the vendor's own plist format, and the real contents of a working machine's DerivedData root.
Refresh it after an Xcode major upgrade, since the plist key is the one vendor surface the mapping depends on.

## Measured cost

`du -sk` on the 19 GB cache took 3.2 s wall clock, so measuring what is reclaimed stays small against the removal it precedes.
