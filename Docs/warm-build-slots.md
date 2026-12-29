---
okf_version: "0.1"
type: Guide
title: Reusing a warm build directory across worktrees
description: Reuse a leased source mirror and DerivedData, and share Xcode compilation results across compatible slots.
tags: [adapters, xcode, apfs, agentlease, caching]
---

# Reusing a warm build directory across worktrees

## Choose what to share

| What the adapter needs | Use | What stays separate |
| --- | --- | --- |
| Fewer copies of build products and incremental builds across checkouts | One `WarmBuildSlot` | Each agent edits its own worktree. Builds take turns in the slot. |
| One build to overlap another slot's tests | [A `WarmBuildSlotPool` with a shared compilation cache](#share-compilation-results-across-slots) | Each slot owns its source mirror and DerivedData until its products are released. |
| Builds to run in the original worktrees | [`XcodeCompilationCache`](#keep-worktree-specific-deriveddata) | Each worktree keeps its own DerivedData, products and incremental build record. |

Use the adapter's host admission in all three cases. A shared compilation
cache saves compiler work. The default `host:compile` lease limits competing
builds on the same account. Never let independent builds write to the same
DerivedData directory concurrently.

## Prepare a warm slot

Use `WarmBuildSlot` in a private adapter when several worktrees
can build at the same source path. Each key gets a `src/` mirror and a sibling
`DerivedData/`. The next invocation syncs its selected worktree into that same
mirror. Byte-identical regular files with matching permissions keep their inode
and timestamp. A changed regular file receives a timestamp later than the
previous entry at that path. When a coarse volume needs another clock tick,
sync can wait up to one second before handing off the slot. A preexisting
timestamp far in the future can keep replacements ahead of the clock and
cause extra rebuilds until wall time catches up. New and changed regular
files use APFS clones where supported, with an ordinary copy on unsupported
filesystems or across volumes. The prepared slot reports counts of cloned, copied and unchanged regular files.
A build can edit its mirrored regular files independently of the worktree.

Create a dedicated 0700 pool directory in an adapter-owned location outside the
worktrees. Use canonical absolute paths with real directory components. The
worktree root must belong to the effective user and forbid group and other writes. Supply
a key derived from the canonical Git common directory and the adapter's cache
compatibility inputs, such as its schema, toolchain, configuration and SDK.
Linked worktrees can then share a key across revisions and uncommitted edits.
Use `git rev-parse --path-format=absolute --git-common-dir` to identify the
shared repository. Keep branch names, checkout paths and commit IDs out of
the shared key. Record them separately as evidence of what was built.
Include a slot number if your adapter offers multiple independent slots. Each
additional slot has its own DerivedData and can overlap another slot's test
runtime. Compilation still takes the account-wide `host:compile` lease.
Constructing the slot reads the pool identity and exposes the planned paths and
exclusive lease resource. Creation and synchronization happen in `withPreparedSlot`.

## Share compilation results across slots

An unchanged build in a warm slot can skip compilation and linking. When Xcode
does schedule a compilation, it can also reuse results from a content-addressable
store (CAS). The store identifies files by their contents. Xcode decides
whether the compiler inputs match. This helps when another slot already compiled the same inputs or
when a worktree switches back to an earlier version of a file. A cache hit can
still leave work such as linking, copying resources and running scripts.

For example, an adapter can route many worktrees through two compatible slots.
Give each slot a distinct key and both slots the same `compilationCacheKey` in
the same directory. Keep the compatibility inputs in both keys.

```swift
let slots = try (0..<2).map { number in
    try WarmBuildSlot(
        poolDirectory: pool,
        key: "\(compatibilityKey)/slot-\(number)",
        compilationCacheKey: compatibilityKey
    )
}
let slotPool = try WarmBuildSlotPool(slots: slots)

try await slotPool.withPreparedSlot(
    worktree: worktree, environment: environment, waitSeconds: 60, including: includeInput
) { slot in
    try await buildAndTest(in: slot)
}
```

The pool requires at least one slot and rejects duplicate lease resources.
It tries the slots in order without waiting and prepares the first free one.
If the first slot is running tests, a build can use the second. When all slots
are busy, the caller joins the normal AgentLease queue for one randomly chosen
slot. This distributes callers across queues. Another slot may free up sooner.
The probes and queued wait share one `waitSeconds` budget. Zero allows only
the probes. Omitting the limit allows an unbounded wait.

Only a timeout on the slot's own lease during acquisition advances the search.
Cache and registry errors, cancellation, and errors from the adapter's input
filter or operation propagate to the caller. The operation runs at most once.
The adapter supplies `includeInput` to select files and `buildAndTest` to run
both phases inside the lease. See the [adapter example](#adapter-example) for
how to pass the lease descriptors to the build.

The pool can tell that a slot is busy, but it cannot tell why. It sees only
work holding the lease. A Mac app opened by hand after the operation ends
doesn't hold the lease, so the next build in that slot can replace the app.
Export a copy before returning if someone needs to keep using it.

Each slot keeps its own `src/` and `DerivedData/`. Both use one private
`cas-<digest>.noindex/` directory directly under the pool. The cache key is
hashed independently of the slot key. Keep separate caches for incompatible
inputs or different trust boundaries. Omit `compilationCacheKey` or pass
`nil` to leave Xcode's cache settings unchanged.

For a preview, show each candidate's `xcodebuildArguments`. The pool can only
choose a slot at execution time. Append the prepared slot's arguments once
as literal arguments. They include
`-derivedDataPath` and, when enabled, the shared cache path, compilation caching
and Swift and Clang prefix mapping. Each compiler sees the actual source mirror
as `/^wt` and the whole DerivedData root as `/^dd`. This covers paths such as
`DerivedData/SourcePackages/checkouts` outside a target's project directory.
The mappings include the short spellings of macOS temporary paths and preserve
inherited mappings. Check for conflicting overrides, paths outside these roots,
debugger source lookup and coverage reports in the consuming project. The
helper leaves indexing, coverage and diagnostic verbosity to the adapter.

Use a pool path without control characters, `$`, `=`, double quotes or backslashes
when opting in. Xcode can expand or misparse these in settings and generated
files. Spaces are supported. These restrictions apply to the pool path only.

The plan exposes `compilationCache?.directory` and `compilationCache?.resource`.
`withPreparedSlot` takes the cache resource in shared mode together with the
exclusive slot resource before creating either directory. Pass **all**
`slot.leaseDescriptors` to each supervised child. For cache removal, the
adapter must take the cache resource **exclusively** in the same registry.
Removing one slot leaves the shared store available to other slots. The
adapter owns retention and disk limits.

## Keep worktree-specific DerivedData

If an adapter already owns each checkout's DerivedData, it can use
`XcodeCompilationCache` directly. The adapter keeps its existing directory
leases and working directory. Planning only validates path syntax and derives
the shared store name. Use an existing user-owned pool with no symlink
components or group or world write access. Keep the store outside worktree
cleanup. The same pool and key select the same store and lease as a warm slot.

```swift
let cache = try XcodeCompilationCache(poolDirectory: pool, key: compatibilityKey)
let settings = try cache.xcodebuildArguments(
    sourceDirectory: checkout, derivedDataDirectory: derivedData
)
let arguments = ["-derivedDataPath", derivedData] + buildArguments + settings

try await cache.withPreparedCache(environment: environment) { store, cacheLocks in
    try await HostCompilationAdmission().withLease(environment: environment) { host in
        try store.revalidate()
        try await runCompiler(arguments, checkoutLocks + cacheLocks + host.inheritedDescriptors())
    }
}
```

Here `runCompiler` represents the adapter's supervised launch and
`checkoutLocks` holds its existing checkout and DerivedData lease descriptors.
Pass the settings once at command scope so
package targets see them. The helper maps nested roots in order of specificity.
Use canonical absolute paths without the ambiguous characters listed above
for all three directories. The execution scope creates a private store under
a shared lease, reusing one if present. For maintenance, resolve
`cache.resourceName()` and take it exclusively in the host registry.

For a checkout at `/work/A` with DerivedData inside it, inspect the
[generated arguments](../Sources/AgentBuildCore/XcodeCompilationCache.swift).
`SWIFT_OTHER_PREFIX_MAPPINGS` and `CLANG_OTHER_PREFIX_MAPPINGS` should both
contain the following value as part of a single literal argument.

```text
$(inherited) "/work/A/DerivedData=/^dd" "/work/A=/^wt"
```

In worktree B the left sides change. The prefixes on the right and the
`COMPILATION_CACHE_CAS_PATH` value must match A. Mapping only the project
directory misses compiler inputs under other parts of the checkout or
DerivedData. Check fixtures that locate resources relative to Swift's
`#filePath`. A mapped path may have no corresponding file on disk.

## Adapter example

This build-only function takes the private adapter's admitted paths, executable
identities, scheme, child environment and retained resource descriptors. Supply
canonical project-relative input paths. For example, pass
`["App.xcworkspace", "App.xcodeproj"]` as `inputDirectories` to admit both
bundles and their contents. Supply selected individual files in `inputFiles`.
For a submodule, select the required files or explicitly admit its whole tree.
The session evidence directory lives outside the pool.
`consume` lets the adapter revalidate evidence, record
the native outcome and export a product before another caller can reuse the slot.

```swift
import AgentBuildCore
import Foundation

func buildInSlot(
    worktree: String, slotPool: WarmBuildSlotPool, inputFiles: [String], inputDirectories: [String],
    workspace: String, scheme: String, xcodebuild: String, adapterExecutable: String,
    coordinatorEnvironment: [String: String], childEnvironment: [String: String], sessionLogs: String, retainedLocks: [Int32],
    consume: @Sendable (CapturedNativePhase, PreparedBuildSlot) async throws -> Void
) async throws {
    // Include ancestors so the mirror can descend to each selected input.
    var selected = Set<Data>()
    for file in inputFiles + inputDirectories {
        var prefix = ""
        for component in file.split(separator: "/") {
            prefix += (prefix.isEmpty ? "" : "/") + component
            selected.insert(Data(prefix.utf8))
        }
    }
    let paths = selected
    let directoryPrefixes = inputDirectories.map { Array(($0 + "/").utf8) }
    try await slotPool.withPreparedSlot(
        worktree: worktree, environment: coordinatorEnvironment,
        including: { path in
            paths.contains(Data(path.utf8)) || directoryPrefixes.contains { path.utf8.starts(with: $0) }
        }
    ) { slot in
        let command = try DarwinWorkloadCommand(
            executable: xcodebuild,
            arguments: ["-workspace", workspace, "-scheme", scheme, "build"] + slot.xcodebuildArguments,
            workingDirectory: slot.sourceDirectory, environment: childEnvironment
        )
        let phase = try await HostCompilationAdmission().withLease(environment: coordinatorEnvironment) { compile in
            try await CapturedNativePhaseRunner().run(
                helperExecutable: adapterExecutable, command: command,
                retainedLockDescriptors: retainedLocks + slot.leaseDescriptors + compile.inheritedDescriptors(),
                nativeWorkingDirectoryDescriptor: slot.sourceDirectoryDescriptor,
                artifactRoot: sessionLogs
            )
        }
        try await consume(phase, slot)
    }
}
```

Use the coordinator's account-wide registry settings for both lease calls.
The child environment controls the tools and settings visible to Xcode.

For test routes, keep both `build-for-testing` and `test-without-building`
inside the slot operation. Use `XcodePhaseRunner.run(_:testMode:...)` (or
`HostCompilationAdmission` followed by `HostTestAdmission`) so compilation
acquires `host:compile` for the first phase, releases it, and then test
execution acquires shared `host:test` (`.standard`) or exclusive `host:compile`
and `host:test` (`.performance`). The slot lease and directory
descriptor are borrowed through the end of the operation. Pass the slot lease
descriptors alongside each phase's host lease descriptors to supervised
children and await retirement. Use the same account registry for every
participant accessing a pool. Let `withPreparedSlot` acquire the slot before
host admission. Cleanup must take that same resource exclusively before
removing the slot.

There is no priority inheritance. A high request for an occupied slot waits
through the normal owner's entire turn in the host queue, its work and slot
release. It cannot raise that owner's priority or take the slot early.
Acquire the slot and any other locks, including UI locks and leases in other
registries, before `host:test`. Never acquire them while holding `host:test`.

## Input and output policy

- The predicate receives each worktree-relative name encountered on disk,
  including directories. Returning false for a directory prunes its subtree.
  For a Git project an adapter can start with NUL-delimited tracked and
  nonignored untracked paths, then add declared ignored inputs and submodule
  contents. The mirror skips Git control entries named `.git`. Routes needing
  Git metadata must supply it explicitly, for example as an admitted revision
  for a build script.
- The slot owns the entire `src/` directory. Every sync removes entries outside
  the selected tree, including files a previous build generated there. Keep
  reusable generated outputs in a separate adapter-owned location, include
  generated inputs in the mirror, or regenerate them under graph ownership.
  Model sibling packages, external symlink targets, and absolute paths in
  project files before adopting the route.
- Mirroring handles regular file bytes and POSIX permission bits, directories
  and UTF-8 symbolic links. The default `.withinSource` policy rebases absolute
  links spelled under the canonical worktree root to relative links in the mirror.
  Before handoff it verifies that every selected link, including chained links,
  resolves beneath `src/`. Dangling links, cycles and escapes fail preparation.
  An adapter that requires literal link targets can pass
  `symlinkPolicy: .preserveLiteral`. This restores the earlier behavior and lets
  build tools read or write the external referent. These checks apply to links
  in the prepared mirror. The adapter controls the build command and other
  paths the command can access. Inputs whose build semantics depend on extended attributes,
  ACLs or source directory metadata need additional adapter handling.
- A successful sync describes a sequential read of a live worktree. The mirror
  checks observed entries for changes while reading. Keep the adapter's source
  observations and revalidation for edits racing admission. The slot's stable
  path is its execution location. Record the originating worktree separately.
- The operation starts after the mirror is ready. A failed or cancelled sync
  may leave partial files in the slot. The next owner reconciles against the
  actual directory under its lease. Recovery restores permissions on read-only
  mirror directories and clears user immutable and append-only flags on owned
  slot copies, including stale temporary clones. Locked files with multiple hard
  links require the owner to resolve them, since all names share the flags.
  Use session-owned paths for raw logs and
  result bundles, and export any products that must survive the next build.
  Keep slot cleanup coordinated with ownership and the adapter's retention
  policy.

## Verify the shared mechanism

Run `make test-xcode-slot` to exercise the mirror and cache with real macOS Xcode
builds. This dedicated route runs outside the shared `host:test` wrapper
because each build inside the test acquires per-phase `host:compile` admission.
The fixture switches to a second source tree with identical inputs, makes a
same-size edit with the original source timestamp, then switches back. It
checks that the identical build skips Swift compilation and executes each
built product to verify which source it contains.

A second fixture uses a fresh cache and two independent slots. Swift sources
in the mirror import a local C package under DerivedData so both root mappings
matter. It checks for actual cache misses and replays, an unchanged incremental
build, an edit and a return to the cached version. It runs each product.
See the [Xcode tests](../Tests/AgentBuildCoreTests/WarmBuildSlotXcodeTests.swift)
for the exact Swift and Clang diagnostics.

## Verify an adapter across worktrees

Start with two disposable worktrees at the same commit, a fresh shared store
and separate empty DerivedData directories. Use two distinct slot keys if
testing slots. Keep the toolchain, SDK, target, configuration and generated
inputs identical. Temporarily append
[`COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES`](https://developer.apple.com/documentation/xcode/build-settings-reference#Compilation-Caching-Diagnostic-Info)
to both commands. Compare the raw build logs and verify the resulting products.

| Build | What to check |
| --- | --- |
| A | Cache misses populate the store. Record elapsed time. |
| B, first build | Look for Swift `Replay cache hit` and Clang `replayed cache hit: llvmcas://` on matching tasks. Check the app target as well as dependencies. |
| B, unchanged | Xcode can skip `SwiftCompile` and `CompileC` entirely. Zero scheduled compilations is an incremental success. |
| B, edit then revert | Verify the product reflects each change. Time the first edit and check for replay when returning to the earlier inputs. |

If B misses, compare the effective arguments, generated files and paths outside
the two mapped roots. A generated revision string can change the compiler input.
Even 100% of cacheable tasks can leave linking, signing and scripts to run.
Compare end-to-end times including mirror sync and the first edit.

Check that B still builds incrementally when A's inputs are unavailable.
Replayed Swift `.d` files can refer to A. If that happens with explicit
modules, evaluate [Swift Build's dependency scanner](https://github.com/swiftlang/swift-build/blob/cf88f0e5e6157e875ca2f212a8bfaf60e4fbc449/Sources/SWBCore/SpecImplementations/Tools/SwiftCompiler.swift#L1163-L1175)
using `SWIFT_DEPENDENCY_REGISTRATION_MODE=dependency-scanner` in the adapter.
The helper leaves this setting to the adapter. Use a new cache key when
changing the compiler's output format so incompatible entries cannot replay.
