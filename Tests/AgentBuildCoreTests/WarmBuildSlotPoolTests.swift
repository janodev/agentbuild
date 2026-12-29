import AgentBuildCore
import AgentBuildTestSupport
import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension WarmBuildSlotTests {
    @Test func poolRejectsEmptyAndDuplicateSlots() throws {
        #expect(throws: BuildSlotError.emptyPool) { try WarmBuildSlotPool(slots: []) }
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let duplicate = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one", compilationCacheKey: "other")
        #expect(throws: BuildSlotError.duplicateSlot(slots[0].resource)) {
            try WarmBuildSlotPool(slots: slots + [duplicate])
        }
    }

    @Test func poolPreparesFirstFreeSlotWithSuppliedInputPolicy() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        try Data().write(to: f.a.appendingPathComponent("excluded"))
        try FileManager.default.createSymbolicLink(atPath: f.a.path + "/link", withDestinationPath: "missing")

        let selected = try await pool.withPreparedSlot(
            worktree: f.a.path, environment: f.base.environment, symlinkPolicy: .preserveLiteral,
            including: { $0 != "excluded" }
        ) { slot async throws -> String in
            #expect(try FileManager.default.contentsOfDirectory(atPath: slot.sourceDirectory) == ["link"])
            #expect(slot.xcodebuildArguments == slots[0].xcodebuildArguments)
            #expect(slot.leaseDescriptors.count == 2)
            #expect(try f.base.available())
            return slot.derivedDataDirectory
        }
        #expect(selected == slots[0].derivedDataDirectory)
        #expect(!FileManager.default.fileExists(atPath: slots[1].sourceDirectory))
    }

    @Test(arguments: [0.0, 2.0])
    func poolSkipsBusyFirstSlotSharingTheCache(waitSeconds: Double) async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        try await f.use(f.a, key: "one", cacheKey: "profile") { _ in
            let selected = try await pool.withPreparedSlot(
                worktree: f.b.path, environment: f.base.environment, waitSeconds: waitSeconds, including: { _ in true }
            ) { $0.sourceDirectory }
            #expect(selected == slots[1].sourceDirectory)
        }
    }

    @Test func poolFailsWithoutQueuingWhenAllSlotsAreBusyAndWaitIsZero() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        let holders = try slots.map { try f.hold($0.resource) }
        defer { holders.forEach { $0.release() } }
        await #expect(throws: LeaseSetError.timedOut(slots[1].resource)) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: 0, including: { _ in true }
            ) { _ in Issue.record("Ran without an available slot") }
        }
        #expect(f.slotWaits.isEmpty)
    }

    @Test func poolQueuesForOneSlotAndUsesItWhenReleased() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        let holders = try slots.map { try f.hold($0.resource) }
        defer { holders.forEach { $0.release() } }
        let task = Task {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: 5, including: { _ in true }
            ) { $0.sourceDirectory }
        }
        defer { task.cancel() }
        let resource = try await f.queuedSlot()
        let index = try #require(slots.firstIndex { $0.resource == resource })
        holders[index].release()
        #expect(try await task.value == slots[index].sourceDirectory)
        #expect(f.slotWaits.isEmpty)
    }

    @Test func poolCancellationRemovesTheQueuedWait() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        let holders = try slots.map { try f.hold($0.resource) }
        defer { holders.forEach { $0.release() } }
        let task = Task {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, including: { _ in true }
            ) { _ in Issue.record("Ran after cancellation") }
        }
        defer { task.cancel() }
        _ = try await f.queuedSlot()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(f.slotWaits.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func poolTimesOutWhileQueuedForItsOnlySlot() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slot = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one")
        let pool = try WarmBuildSlotPool(slots: [slot])
        let holder = try f.hold(slot.resource)
        defer { holder.release() }
        await #expect(throws: LeaseSetError.timedOut(slot.resource)) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: 0.1, including: { _ in true }
            ) { _ in Issue.record("Ran while the only slot was busy") }
        }
        #expect(f.slotWaits.isEmpty)
    }

    @Test(arguments: [true, false])
    func poolNeverRetriesOperationTimeout(namingSlot: Bool) async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        let error = LeaseSetError.timedOut(namingSlot ? slots[0].resource : HostCompilationAdmission.resource)
        await confirmation("operation started once") { started async -> Void in
            await #expect(throws: error) {
                try await pool.withPreparedSlot(
                    worktree: f.a.path, environment: f.base.environment, including: { _ in true }
                ) { _ in
                    started()
                    if namingSlot { throw error }
                    let compiler = try f.hold(HostCompilationAdmission.resource)
                    defer { compiler.release() }
                    try await HostCompilationAdmission().withLease(environment: f.base.environment, waitSeconds: 0) { _ -> Void in
                        Issue.record("Bypassed compilation admission")
                    }
                }
            }
        }
        try await f.use(f.b, key: "one") { _ in }
    }

    @Test func poolNeverRetriesInputFilterTimeout() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        try Data().write(to: f.a.appendingPathComponent("input"))
        let error = LeaseSetError.timedOut(slots[0].resource)
        await confirmation("input filtered once") { filtered async -> Void in
            await #expect(throws: error) {
                try await pool.withPreparedSlot(worktree: f.a.path, environment: f.base.environment, including: { _ in
                    filtered()
                    throw error
                }) { _ in Issue.record("Ran after a failed sync") }
            }
        }
    }

    @Test func poolPropagatesCacheTimeoutDespiteFreeUncachedSlot() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let first = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one", compilationCacheKey: "profile")
        let other = try WarmBuildSlot(poolDirectory: f.pool.path, key: "two")
        let pool = try WarmBuildSlotPool(slots: [first, other])
        let cache = try #require(first.compilationCache)
        let maintenance = try f.hold(cache.resource)
        defer { maintenance.release() }
        await #expect(throws: LeaseSetError.timedOut(cache.resource)) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: 2, including: { _ in true }
            ) { _ in Issue.record("Skipped cache maintenance") }
        }
        try await f.use(f.a, key: "one") { _ in }
    }

    @Test func poolPropagatesRegistryAdmissionTimeout() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let pool = try WarmBuildSlotPool(slots: f.slots())
        let gate = open(f.base.registry.path + "/" + RegistryGate.fileName, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(gate >= 0)
        defer { _ = close(gate) }
        try #require(flock(gate, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: LeaseSetError.timedOut("registry")) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: 0, including: { _ in true }
            ) { _ in Issue.record("Bypassed registry admission") }
        }
    }

    @Test(arguments: [-1.0, Double.infinity])
    func poolRejectsInvalidWaitBeforeTryingAFreeSlot(_ seconds: Double) async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let pool = try WarmBuildSlotPool(slots: f.slots())
        await #expect(throws: LeaseSetError.invalidWaitSeconds(seconds)) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: seconds, including: { _ in true }
            ) { _ in Issue.record("Ran with invalid wait") }
        }
    }

    @Test func poolDoesNotTurnExpiredPositiveWaitIntoAFreeAttempt() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let slots = try f.slots()
        let pool = try WarmBuildSlotPool(slots: slots)
        await #expect(throws: LeaseSetError.timedOut(slots[0].resource)) {
            try await pool.withPreparedSlot(
                worktree: f.a.path, environment: f.base.environment, waitSeconds: .leastNonzeroMagnitude,
                including: { _ in true }
            ) { _ in Issue.record("Ran after the budget expired") }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.pool.path).isEmpty)
    }
}

private extension WarmBuildSlotTests.Fixture {
    func slots() throws -> [WarmBuildSlot] {
        try ["one", "two"].map { try WarmBuildSlot(poolDirectory: pool.path, key: $0, compilationCacheKey: "profile") }
    }

    func hold(_ resource: String) throws -> FileLock {
        let lock = try FileLock(resource: ResourceName(resource), paths: base.paths)
        try #require(try lock.tryAcquire())
        return lock
    }

    var slotWaits: [WaitRecord] {
        let directory = base.registry.appendingPathComponent(WaitRecord.directoryName)
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (files ?? []).compactMap { WaitRecord.live(at: $0.path) }
    }

    func queuedSlot() async throws -> String {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let waits = slotWaits
            if !waits.isEmpty {
                try #require(waits.count == 1)
                return try #require(waits.first?.current?.resource.value)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CompilationFixture.Failure.expected
    }
}
