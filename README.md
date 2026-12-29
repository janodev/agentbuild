# AgentBuild

**Several coding agents building on one Mac, without slowing each other down.**

<img src="Docs/hero.png" width="800" alt="Four robots at their desks, each connected to the same computer. One is compiling and three wait for their turn, while two phones run tests.">

When each agent compiles its own copy of a project, they compete for the CPU and
fill the disk with build products. AgentBuild makes them take turns, and lets
each one reuse what the others already built.

- **One build at a time.** Each build can use every core, while other agents run
  their tests.
- **One folder for all the worktrees.** A new worktree continues from the last
  build instead of compiling everything, and there is one copy of the build
  products.
- **Any language.** Put `agentbuild run` before any build command. For Xcode
  projects it can also share Apple's compilation cache.

```sh
agentbuild run --resource host:compile -- /usr/bin/swift build
```

To share folders and caches, you write a small driver for your project, called
an [adapter](#building-a-project-adapter).

[How it works](#how-it-works) · [Install](#requirements-and-install) · [Quick start](#quick-start) · [Companion tools](#companion-tools) · [Documentation](#documentation)

## How it works

[<img src="Docs/how-it-works.png" alt="Five steps from left to right: one worktree per agent, one command, one build at a time, reuse what is already built, and one simulator per test run.">](Docs/how-it-works.pdf)

This is an iOS project with three agents: A is building, B is waiting, and C is
testing. The [full diagram](Docs/how-it-works.pdf) (PDF) explains each step.

## How multiple worktrees compile in a single folder

Worktrees usually have small differences, so compiling serially to a single folder is cheaper and faster.

This feature is based on *APFS clones*. An APFS clone is an independent file that initially shares disk blocks with the
original. When either file is edited, only the changed blocks allocate new
storage. 

```text
Worktree A ──┐                                  ┌── src/ (APFS-cloned mirror)
Worktree B ──┼─▶ WarmBuildSlot (exclusive lock) ┼── DerivedData/ (reused cache)
Worktree C ──┘                                  └── host:compile held during compile
```

Suppose worktrees A and B each have their own edits. When either builds,
`WarmBuildSlot` takes an exclusive lock on a reusable build slot (`src/` plus a
sibling `DerivedData/`) and syncs `src/` to match that worktree:

1. Files removed from the worktree are removed from `src/`.
2. Files whose bytes and permissions already match are left untouched.
3. New or changed files are APFS-cloned into `src/` and stamped with a newer
   modification time to hint that compilation is required.

Because Xcode uses all available CPU cores while compiling, taking turns on one
slot avoids CPU contention while letting both worktrees reuse the same warm
`DerivedData` and saving GB of disk space. If you want one worktree
running tests while another compiles, an adapter can use multiple numbered
slots, each with its own `DerivedData`, while compilation still serializes on
`host:compile`.

Compatible slots can also share Xcode's content-addressable compilation cache
(CAS). A warm slot can skip unchanged work entirely. When compilation is
necessary, Xcode can replay a result produced in another slot or on an earlier
branch. To opt in, pass the same `compilationCacheKey` to slots in one pool and
append `slot.xcodebuildArguments` to the build command. These arguments set
the slot's DerivedData path and map both the source and DerivedData roots for
Swift and Clang. Adapters keeping separate DerivedData in each checkout can
use [XcodeCompilationCache directly](Docs/warm-build-slots.md#keep-worktree-specific-deriveddata).
See the [warm slot example](Docs/warm-build-slots.md#adapter-example).

## Architecture

`agentbuild` provides built-in generic commands (`doctor`, `run`) and routes
project commands to independently installed sibling executables via POSIX
`exec`:

```text
agentbuild doctor                                     → check local toolchain availability
agentbuild run --resource ... -- ...                  → run a leased command and save raw logs + manifest
agentbuild performance-test [--wait-seconds N] -- ... → hold exclusive host:compile + host:test for benchmarks
agentbuild example <args>                             → exec agentbuild-example <args>
```

Routing drops the adapter name and replaces the `agentbuild` process directly,
keeping literal arguments, environment, standard streams, inherited file
descriptors, and native signals. It does not search `PATH`, build missing
packages, or acquire leases for the adapter. Project policy, tests, fixtures,
and workflow docs stay in each project's own repository.

## Requirements and install

Requires macOS 27 or later, Swift 6.4 (Swift 6 language mode), and
[AgentLease](https://github.com/janodev/agentlease) with support for `--kind`.

```sh
git clone https://github.com/janodev/agentbuild.git
cd agentbuild
make install
```

`make install` builds a release binary under the account-wide `host:compile`
lease and atomically copies it to `~/Developer/tools/agentbuild` (set `BIN_DIR`
to an absolute directory to install elsewhere; it never symlinks into `.build`).
Add `~/Developer/tools` to `PATH`.

### Updating a build host

Some adapters include the installed `agentlease` binary's digest in their build
identity. Replacing it during a session can make the result inconclusive.
A different digest starts those caches empty, so reserve disk space for new
build products alongside the old caches.

Stop scheduling work and wait for every affected session to finish. Replace
`agentlease` once, install AgentBuild, rebuild and install each adapter against
the same revisions, then update the viewer. Resume scheduling only after the
updates. Leave `policy.json` unchanged throughout.

## Quick start

If you already have a worktree, run AgentBuild from that checkout. To create a
new worktree on APFS, you can install the optional `git-seed-worktree` companion
on your `PATH`. Run this from the root of a finished checkout of the repository.

```sh
git seed-worktree -b feature/login ../login HEAD --seed . --clone-tracked
cd ../login
```

Check local tool availability (`swift`, `xcodebuild`, `agentlease`, and optional
tools):

```sh
agentbuild doctor
agentbuild doctor --json
```

Run any command under explicit exclusive (`--resource`) or shared
(`--shared-resource`) leases, saving logs and `manifest.json` under
`Artifacts/AgentBuild/<run-id>/`:

```sh
agentbuild run \
  --resource example:fixture \
  --json \
  -- /usr/bin/printf '%s\n' 'hello'
```

Run a benchmark or performance-test command exclusively against participating
compilers and normal tests (by default acquiring exclusive `host:compile` and
`host:test` in the account-wide host registry):

```sh
agentbuild performance-test \
  --wait-seconds 60 \
  --json \
  -- /path/to/benchmark-binary --iterations 100
```

Arguments after `--` remain literal with no implicit shell expansion; invoke a
shell explicitly when needed. Use `--working-directory`, `--artifacts-root`,
`--lease-home`, and `--wait-seconds` to configure execution.

### Choosing what waits for what

Builds and tests from every project on the Mac wait for each other according to one
optional file, `~/.agentlease/policy.json`. It says which leases each kind of work
takes. Without the file, these rules apply:

```json
{
  "compile":          { "exclusive": ["host:compile"] },
  "test":             { "shared": ["host:test"] },
  "parallel-test":    { "exclusive": ["host:parallel-test"], "shared": ["host:test"] },
  "performance-test": { "exclusive": ["host:compile", "host:test"] }
}
```

- `compile`: one at a time.
- `test`: any number at once. For suites that run one test after another, or mostly
  wait for a user interface.
- `parallel-test`: one at a time, next to any number of `test` runs. For suites that
  use every core on their own, as `swift test` does by default.
- `performance-test`: alone, with nothing else compiling or testing.

Both commands accept `--priority normal` or `--priority high`. The option wins
over `AGENTLEASE_PRIORITY`, then the policy applies. For example, run
`AGENTLEASE_PRIORITY=high make test` to raise both build and test admission.
The performance-test kind defaults to high, including when its policy entry
only lists resources. Compilation for a benchmark remains a separate compile
request.

To move a waiting task ahead of high-priority work, run `agentlease queue`,
copy its full wait UUID and run `agentlease promote <wait-id>`. Use the same
`AGENTLEASE_HOME` as that wait. For a project registry this is its
`--lease-home` path. For a custom host registry use `AGENTLEASE_COMPILE_HOME`
as the value of `AGENTLEASE_HOME`. The viewer offers **Run Next** on the
same wait. Promotion ends when that acquisition finishes. A later test
phase has its own wait and priority.

The order is **Pause → Run Next → high → normal**. Higher ranks reserve
the whole request. At equal rank the oldest waiter has precedence on its
first unacquired resource. Shared readers remain compatible. Running work
finishes. A continuous stream of higher-ranked requests can keep lower
ranks waiting indefinitely.

Priority does not pass to a build slot's current owner. If a normal task holds
the slot a high task needs, the high task waits through the owner's entire
turn in the host queue and until it releases the slot.

**Take every other lock before `host:test`.** Never wait for a UI lock,
a lease in another registry or another outside lock while holding `host:test`.
A queued exclusive waiter can block a new shared test, completing a cycle.
The cycle search cannot see external waits or tools without wait records.

Use `agentlease pause` to drain and hold the policy resources and `agentlease
resume` in another terminal to release them. The commands must use the same
registry as the work. For a custom host root set `AGENTLEASE_HOME` to the value
of `AGENTLEASE_COMPILE_HOME` when invoking AgentLease directly.

**Drain the queue and rebuild all tools and adapters together.** Run Next
requires the same AgentLease revision across participants. Leave priority
keys out of `policy.json` until every reader has been rebuilt. Older strict
readers reject the whole file. Tools predating priority silently ignore
`AGENTLEASE_PRIORITY`, even an invalid value, and never yield to the queue.
A stream of these clients can starve a pause or performance test indefinitely.
All versions still respect held kernel locks.

Adapters and `agentbuild performance-test` read the file whenever they need a lease,
so a change applies to the next one without rebuilding anything. In a Makefile, name
the kind and compile first:

```sh
agentlease run --kind compile -- swift build --build-tests
agentlease run --kind parallel-test -- swift test --skip-build
```

A file that is not valid stops the command. An adapter follows the file once it is
built with a version of AgentBuild that reads it. See AgentLease's
[lease policy](https://github.com/janodev/agentlease/blob/main/Docs/lease-policy.md)
for the format.

### Building a project adapter

To add project workflows (such as `agentbuild example build` or
`agentbuild example test`), create a private Swift package in that repository,
for example `Tools/ExampleBuild` (the final directory component must differ from
`agentbuild`, ignoring case), depending on pinned revisions of `AgentBuildCore`
and `AgentBuildCLISupport`:

1. Register your project commands and `NativeWorkerCommand` from
   `AgentBuildCLISupport`.
2. Use `WarmBuildSlot`, `XcodeExecutionPlan` / `XcodePhaseRunner`,
   `ExecutedTests`, and `RepositorySourceSnapshot` as needed.
3. Copy the compiled `agentbuild-example` release executable beside `agentbuild`
   (or set `AGENTBUILD_ADAPTER_EXAMPLE_EXECUTABLE` to an absolute path).

See [Docs/building-an-adapter.md](Docs/building-an-adapter.md) for a minimal
package and checklist.

## Companion tools

- **AgentBuild** (this repo): coordinates builds and tests, shares warm build slots across worktrees, and records native logs and results.
- [AgentLease](https://github.com/janodev/agentlease): coordinates shared resources with kernel locks (`host:compile`, caches, artifacts).
- [SimLease](https://github.com/janodev/simlease): leases reusable iOS simulators for faster runs (with optional disposable create/destroy for clean state) and queues macOS UI automation.
- [SimSlim](https://github.com/janodev/simslim): disables unneeded Simulator background services to reduce memory use.
- [AgentBuild Viewer](https://github.com/janodev/AgentBuildViewer): shows which tasks are executing and which ones wait for them, in a window and the menu bar.
- **git-seed-worktree** creates a new Git worktree that can share tracked file data with an existing checkout on APFS. [Installation instructions](https://github.com/janodev/git-seed-worktree#use)

AgentLease, SimLease, and SimSlim work independently. Project adapters built on
AgentBuild combine them when needed.

## Development

```sh
make build
make release
make test
make test TEST_FILTER=ManagedCLITests
make performance-test TEST_FILTER=HostTestAdmissionTests WAIT_SECONDS=60
```

`SWIFT_JOBS` defaults to all logical CPU cores. Compilation acquires the
account-wide AgentLease `host:compile` resource and releases it before tests
start; normal tests then run under shared `host:test` so concurrent standard
tests and compiles can overlap while remaining mutually exclusive with an
acquired performance-test lease (`HostTestAdmission` `.performance` or
`Scripts/with-test-lease --performance`, which holds exclusive `host:compile`
and exclusive `host:test` cooperatively across participating workloads). The
shared registry defaults to the effective account's `~/.agentlease` (or an
explicit shared `AGENTLEASE_COMPILE_HOME`). Pass `WAIT_SECONDS` to bound test
lease acquisition waits. These are the standard rules, which
[the policy file](#choosing-what-waits-for-what) can change.

Use the dedicated Xcode integration route to check incremental builds,
same-size edits and cross-slot Swift and Clang cache hits. Each build acquires
compilation admission outside the shared `host:test` wrapper.

```sh
make test-xcode-slot
```

## Documentation

| Guide | Covers |
| --- | --- |
| [Docs/index.md](Docs/index.md) | Documentation index |
| [Docs/warm-build-slots.md](Docs/warm-build-slots.md) | Reusing DerivedData across worktrees and sharing Xcode compilation results across slots |
| [Docs/building-an-adapter.md](Docs/building-an-adapter.md) | Minimal adapter package, routing rules, lifecycle phases, and installation |
| [Docs/execution.md](Docs/execution.md) | Owned execution contract, cancellation, exit codes, and raw evidence |
| [Docs/design.md](Docs/design.md) | Architecture, POSIX `exec` handoff, and diagnostics limits |
| [Docs/adapter-modules.md](Docs/adapter-modules.md) | Public library boundaries and private project ownership |

## License

MIT. See [LICENSE](LICENSE).
