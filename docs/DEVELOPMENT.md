# Development

This document is for contributors building or changing AllTheThings from source. The main [README](../README.md) stays focused on using the app.

## Requirements

- macOS 15 Sequoia or newer
- Apple Silicon Mac
- Xcode 16.2 / Swift 6 toolchain

## Build From Source

```sh
cmake --preset default
cmake --build --preset check
cmake --build --preset app
```

The app bundle is written to:

```text
build/AllTheThings.app
```

Run it with:

```sh
cmake --build --preset run
```

## App Icon

Edit [AllTheThings.svg](../Resources/AllTheThings.svg) and regenerate the
tracked ICNS with uv. Set `ICON_DESIGN_SKILL` to the `skills/icon-design`
directory of the AgentSkills checkout or the project's linked skill.

```sh
uv run --script "$ICON_DESIGN_SKILL/scripts/icons.py" Resources/icon-design.json
uv run --script "$ICON_DESIGN_SKILL/scripts/icons.py" Resources/icon-design.json --check
swift "$ICON_DESIGN_SKILL/scripts/check-macos.swift" build/AllTheThings.app "$(mktemp -d)/renders" --dark-tile
```

Build the app before the Swift check. The ICNS contains the 128, 256 and
512 point entries at 1× and 2×. macOS 27 adds a gray backing to smaller
entries for this artwork, so Finder scales down the larger versions.

## Release Packaging

Create a Developer ID Application certificate in your Apple Developer account or in Xcode, then install it in your login keychain. Store notarization credentials once with:

```sh
xcrun notarytool store-credentials "AllTheThings-notary" \
  --apple-id "you@example.com" \
  --team-id "TEAMID1234" \
  --password "app-specific-password"
```

Package a release with:

```sh
APPLE_CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID1234)" \
APPLE_NOTARY_PROFILE="AllTheThings-notary" \
tools/release.sh
```

The script reads the version from `Resources/Info.plist`, runs the test suite, runs sanitizer-backed native safety checks, builds `build/AllTheThings.app`, signs it with hardened runtime, creates and signs a DMG, submits the DMG for notarization, staples and validates the DMG, then writes the DMG, a backup ZIP, and SHA-256 checksums under `build/releases/<version>/`. It always packages the CMake `app` preset, which builds SwiftPM with `swift build -c release`; the `app-debug` preset is only for local diagnosis and is rejected by the release script. Upload the DMG as the primary GitHub Release asset. Upload the ZIP as a backup asset so the in-app updater still has a fallback archive format.

For a local packaging smoke test without Developer ID credentials:

```sh
tools/release.sh --skip-sign --skip-notarize --allow-dirty
```

## Local Secret Scanning

Optional [local secret scanning](development/secret-scanning.md) uses the shared
`secret-scan` skill for staged, tracked and history scans and a pre-commit hook.
It is separate from all build, test, safety, release, and CI entrypoints.

## Native Safety Checks

Run the native safety gate before shipping changes that touch indexing, filesystem watching, raw Darwin APIs, AppKit callbacks, or `@unchecked Sendable` types:

```sh
tools/safety-check.sh
```

The gate rejects previously crash-prone patterns such as `String(cString:)` in app sources, direct `dirent.d_name` / `dirent.d_type` tuple access, and Open With completion blocks that can accidentally touch UI state off-main. It also writes a reviewed high-risk pattern inventory to `build/native-safety-inventory.txt`, runs the focused indexing, exclusion-rule, and FSEvents suites, then reruns those crash-prone paths under Address Sanitizer and Thread Sanitizer when the local Xcode/macOS policy allows sanitizer runtimes to load.

When a sanitizer does not run, the gate ends with `INCOMPLETE` and names it instead of saying that the checks passed. It still exits 0. To fail instead, use:

```sh
tools/safety-check.sh --require-sanitizers
```

For the broader local gate, run:

```sh
tools/safety-check.sh --full
```

The release script runs `tools/safety-check.sh` after the normal test suite. Use `--skip-safety-checks` only for local packaging experiments where sanitizer coverage is intentionally deferred.

## VSCode

The repository includes VSCode workspace tasks:

- `CMake: Build App`
- `CMake: Run App`
- `CMake: Test`
- `CMake: Run Native Safety Checks`
- `CMake: Build Debug App`
- `CMake: Clean App Bundles`

The Run and Debug panel has `Run AllTheThings` and `Debug AllTheThings` configurations. Both build `build/AllTheThings-Debug.app` first, then launch the app executable with CodeLLDB.

Use the VSCode Run and Debug panel configuration named `Debug AllTheThings` for direct app debugging. If prompted to select a launch target for running, choose `LaunchAllTheThings`.

## Architecture

```text
Swift/AppKit UI
        +
ATTCore Swift package
        +
filesystem crawler
        +
mmap-backed snapshot package
        +
FSEvents refresh pipeline
```

The core is isolated in `Sources/ATTCore` so the mmap snapshot and refresh-overlay backend can evolve without rewriting the AppKit table experience.

## Index Storage

The index lives in the application support directory:

- `filename-index-v8.attindex` is the memory-mapped snapshot package: record rows, path lookup data, search postings, and sorted orders.
- `filename-index-structural-delta-v1.bin` and its `.journal` hold the changes since that snapshot. The journal is an append-only log, so a file change is saved without rewriting the snapshot.
- `fsevents-cursors.json` holds, for each root, the last file system event whose changes are saved.

A delta names the snapshot it belongs to and is ignored for any other snapshot.

**Compaction.** When the delta grows large, the index writes a new snapshot that contains it. Indexes with more than 200,000 records build the new package on a separate queue while updates and searches continue. Changes that arrive in the meantime are written into the package as `residualDelta.bin` before it replaces the old one, so no moment exists in which a crash loses them. If another writer installs a snapshot first, the new package is discarded.

**Event cursors.** A cursor advances only after the index that contains its changes is saved. A fresh build removes the cursors of its roots when it starts and sets them when the new index is on disk. If a build is interrupted, the next launch resumes its checkpoint and catches up from the start of that build, or reconciles everything when there is no checkpoint. A catch-up that fails leaves the cursors alone and is repeated after 5 seconds, then with growing delays up to 6 hours.

**Several copies of the app.** These files have one writer. When "Allow multiple instances" is on, the first copy locks `instance.lock` and uses this folder. Each further copy works on a clone of the index in `Instances/<UUID>`, which is removed when it quits or, after a crash, when the next copy starts. A copy that cannot create a folder of its own shows a message and quits, because the shared index must never have two writers.

**Paths.** File system events and requests can name a file through a symbolic link or with other letter case. `IndexedPathMapper` turns such paths into the spelling under which the root was indexed.

## Current Limits

- The crawler reads directories with `readdir` and `lstat` rather than `getattrlistbulk`.
- Search returns at most 2,000 rows.
- Full Disk Access status is informational and conservative; indexing behavior has not been overhauled around macOS privacy prompts yet.

## Memory Diagnostics

Index load, rebuild, refresh, snapshot build, and persistence paths emit `com.allthethings.index` memory log events with `task_vm_info` counters and index structure sizes. For synthetic budget checks without creating files on disk, run:

```sh
ATT_MEMORY_BENCH_RECORDS=250000 swift test --filter optInSyntheticMemoryBenchmark
```

Use a larger value, such as `5000000`, for local stress testing on a machine with enough memory headroom.
Initial scan parallelism defaults to `min(8, max(2, activeProcessorCount))`; set `ATT_INDEX_SCAN_WORKERS` to compare filesystem throughput with a fixed worker count.

For real indexed roots and background catch-up memory attribution, run:

```sh
ATT_PHASE_BENCH_ROOTS="/path/to/indexed/root" \
ATT_PHASE_BENCH_WAIT_FOR_OPTIMIZED=1 \
swift test --filter RealRootPhaseTimingTests
```

The benchmark prints JSON lines for `fullRebuild`, `fullReconcile`, `directFullReconcile`, and, when a child scope exists or `ATT_PHASE_BENCH_SCOPED_ROOTS` is set, `backgroundCatchUpScopedReconcile`. Each line includes `memory_samples` plus a compact `memory_report` with the peak physical footprint, final footprint, classification, and attribution hint. Correlate the `memory_report.peak_label` with `memory_events` such as `reconcile.previousRecords.materialize.*`, `reconcile.merge.*`, `reconcile.heapStore.*`, `optimize.mappedWrite.*`, `optimize.nameGrams.*`, `optimize.extensions.*`, and `optimize.modifiedSort.*` to identify whether a spike comes from scoped whole-index materialization, mapped package construction, postings, sort arrays, or allocator retention.

Each JSON line also includes `memory_events`, which captures the same phase-level memory telemetry in-process. Prefer `memory_events` for investigation reports because it includes exact phase names, physical footprint, RSS, virtual bytes, record counts, path byte totals when they are already materialized, store kind, mapped byte size, heap page count, overlay count, scope count, and whether the reconcile covers all roots.

To reproduce background catch-up against a copy of the user's saved index instead of rebuilding from scratch, use:

```sh
ATT_PHASE_BENCH_LIVE_APP_NAME="AllTheThings" \
ATT_PHASE_BENCH_SCOPED_ROOTS="$HOME/Documents/GitHub" \
ATT_PHASE_BENCH_WAIT_FOR_OPTIMIZED=1 \
swift test --filter RealRootPhaseTimingTests
```
