import AgentBuildCore
import AgentBuildTestSupport
import AgentLeaseCore
import Darwin
import Foundation
import Synchronization
import Testing

@Suite("Account test and performance admission")
struct HostTestAdmissionTests {
    @Test func accountSelectionMatchesCompilationRegistry() throws {
        let env = [
            "HOME": "/tmp/fake-account",
            "AGENTLEASE_HOME": "/tmp/checkout-local",
        ]
        #expect(try HostTestAdmission.selectedRoot(environment: env) == HostCompilationAdmission.selectedRoot(environment: env))
        #expect(try HostTestAdmission.selectedRoot(environment: [
            "AGENTLEASE_COMPILE_HOME": "/tmp/shared-host-registry",
            "AGENTLEASE_HOME": "/tmp/ignored-checkout",
        ]) == "/tmp/shared-host-registry")
        #expect(throws: HostAdmissionError.invalidOverride) {
            try HostTestAdmission.selectedRoot(environment: ["AGENTLEASE_COMPILE_HOME": "relative/path"])
        }
    }

    @Test func plannedResourceSetsMatchModeSemantics() throws {
        let standard = try HostTestAdmission.resourceSet(for: .standard)
        #expect(standard.priority == .normal)
        #expect(standard.leases.map(\.resource.value) == ["host:test"])
        #expect(standard.leases.map(\.mode) == [.shared])

        let performance = try HostTestAdmission.resourceSet(for: .performance)
        #expect(performance.priority == .high)
        #expect(performance.leases.map(\.resource.value) == ["host:compile", "host:test"])
        #expect(performance.leases.map(\.mode) == [.exclusive, .exclusive])
    }

    @Test func admissionFollowsThePolicyOfItsRegistry() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let policy = fixture.registry.appendingPathComponent(LeasePolicy.fileName)
        try Data(#"{"compile": {"exclusive": ["host:compile"], "shared": ["slot"]}, "test": {"exclusive": ["turn"]}}"#.utf8)
            .write(to: policy)
        try await HostCompilationAdmission().withLease(environment: fixture.environment) { lease in
            let resources = try lease.inheritedLeaseDescriptors().map(\.resource)
            #expect(resources == ["host:compile", "slot"])
        }
        try await HostTestAdmission().withLease(environment: fixture.environment) { lease in
            #expect(lease.leases.map(\.resource.value) == ["turn"])
            let descriptors = try lease.inheritedDescriptors()
            #expect(descriptors.count == 1)
        }
        // Whoever holds a resource of the policy is inside a host lease.
        var nested = fixture.environment
        nested[AgentLeasePaths.homeEnvironmentKey] = fixture.registry.path
        nested[ChildEnvironment.heldResourcesKey] = "turn"
        await #expect(throws: HostAdmissionError.nestedAdmission) {
            try await HostCompilationAdmission().withLease(environment: nested) { _ in }
        }

        try Data("{".utf8).write(to: policy)
        await #expect(throws: AgentLeaseFailure.self) {
            try await HostTestAdmission().withLease(environment: fixture.environment) { _ in
                Issue.record("ran without knowing its leases")
            }
        }
    }

    @Test(arguments: ["", "bad\0label", String(repeating: "a", count: 257)])
    func invalidLabelsAreRejectedBeforeRegistryAccess(_ label: String) async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        await #expect(throws: HostAdmissionError.invalidLabel) {
            try await HostTestAdmission().withLease(
                mode: .performance,
                environment: fixture.environment,
                label: label
            ) { _ in }
        }
    }

    @Test func standardTestsOverlapWithEachOtherAndWithCompilationAcrossIndependentCallers() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        try await HostCompilationAdmission().withLease(environment: fixture.environment) { _ in
            try await Task.detached {
                try await HostTestAdmission().withLease(mode: .standard, environment: fixture.environment) { first in
                    #expect(first.mode == .standard)
                    let firstDescriptors = try first.inheritedDescriptors()
                    #expect(firstDescriptors.count == 1)
                    let inherited = try first.inheritedLeaseDescriptors()
                    #expect(inherited.map(\.resource) == ["host:test"])
                    #expect(inherited.map(\.mode) == [.shared])

                    try await Task.detached {
                        try await HostTestAdmission().withLease(
                            mode: .standard, environment: fixture.environment, waitSeconds: 0
                        ) { second in
                            let descriptors = try second.inheritedDescriptors()
                            #expect(descriptors.count == 1)
                            #expect(try !fixture.testAvailable(mode: .exclusive))
                            #expect(try fixture.testAvailable(mode: .shared))
                        }
                    }.value
                }
            }.value
        }
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func performanceTestExcludesCompilationStandardTestsAndOtherPerformanceTests() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let escaped = try await HostTestAdmission().withLease(mode: .performance, environment: fixture.environment) { lease in
            #expect(lease.mode == .performance)
            #expect(lease.registryRoot == fixture.registry.path)
            let descriptors = try lease.inheritedDescriptors()
            #expect(descriptors.count == 2)
            let inherited = try lease.inheritedLeaseDescriptors()
            #expect(inherited.map(\.resource) == ["host:compile", "host:test"])
            #expect(inherited.map(\.mode) == [.exclusive, .exclusive])

            #expect(try !fixture.available())
            #expect(try !fixture.testAvailable(mode: .shared))
            #expect(try !fixture.testAvailable(mode: .exclusive))

            await #expect(throws: LeaseSetError.timedOut("host:compile")) {
                try await Task.detached {
                    try await HostCompilationAdmission().withLease(environment: fixture.environment, waitSeconds: 0) { _ in }
                }.value
            }
            await #expect(throws: LeaseSetError.timedOut("host:test")) {
                try await Task.detached {
                    try await HostTestAdmission().withLease(mode: .standard, environment: fixture.environment, waitSeconds: 0) { _ in }
                }.value
            }
            await #expect(throws: LeaseSetError.timedOut("host:compile")) {
                try await Task.detached {
                    try await HostTestAdmission().withLease(mode: .performance, environment: fixture.environment, waitSeconds: 0) { _ in }
                }.value
            }
            return lease
        }
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
        #expect(throws: HostAdmissionError.expiredLease) { try escaped.inheritedDescriptors() }
        #expect(throws: HostAdmissionError.expiredLease) { try escaped.inheritedLeaseDescriptors() }
    }

    @Test func nestedSameProcessHostAdmissionIsRejectedOnSameRegistryButAllowedOnIsolatedRegistry() async throws {
        let primary = try CompilationFixture()
        defer { primary.remove() }
        let isolated = try CompilationFixture()
        defer { isolated.remove() }

        // Holding shared host:test must never synchronously acquire host:compile or another host lease
        // on the same registry (prevents AB/BA deadlock with a waiting performance test).
        try await HostTestAdmission().withLease(mode: .standard, environment: primary.environment) { _ in
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostCompilationAdmission().withLease(environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .standard, environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .performance, environment: primary.environment, waitSeconds: 0) { _ in }
            }
            // Different isolated registry remains allowed.
            try await HostCompilationAdmission().withLease(environment: isolated.environment, waitSeconds: 0) { _ in }
        }

        // Holding host:compile rejects nested compilation and test/performance admission on the same registry.
        try await HostCompilationAdmission().withLease(environment: primary.environment) { _ in
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostCompilationAdmission().withLease(environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .standard, environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .performance, environment: primary.environment, waitSeconds: 0) { _ in }
            }
        }

        // Holding performance rejects nested compilation and test admission on the same registry.
        try await HostTestAdmission().withLease(mode: .performance, environment: primary.environment) { _ in
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostCompilationAdmission().withLease(environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .standard, environment: primary.environment, waitSeconds: 0) { _ in }
            }
            await #expect(throws: HostAdmissionError.nestedAdmission) {
                try await HostTestAdmission().withLease(mode: .performance, environment: primary.environment, waitSeconds: 0) { _ in }
            }
        }
    }

    @Test func inheritedEnvironmentHostMarkersRejectNestedAcquisitionOnlyForMatchingRegistry() async throws {
        let primary = try CompilationFixture()
        defer { primary.remove() }
        let other = try CompilationFixture()
        defer { other.remove() }

        let heldTestOnPrimary: [String: String] = [
            HostCompilationAdmission.homeEnvironmentKey: primary.registry.path,
            AgentLeasePaths.homeEnvironmentKey: primary.registry.path,
            ChildEnvironment.heldResourcesKey: "host:test",
        ]
        await #expect(throws: HostAdmissionError.nestedAdmission) {
            try await HostCompilationAdmission().withLease(environment: heldTestOnPrimary, waitSeconds: 0) { _ in }
        }
        await #expect(throws: HostAdmissionError.nestedAdmission) {
            try await HostTestAdmission().withLease(mode: .performance, environment: heldTestOnPrimary, waitSeconds: 0) { _ in }
        }

        let heldCompileOnPrimary: [String: String] = [
            HostCompilationAdmission.homeEnvironmentKey: primary.registry.path,
            AgentLeasePaths.homeEnvironmentKey: primary.registry.path,
            ChildEnvironment.heldResourcesKey: "host:compile",
        ]
        await #expect(throws: HostAdmissionError.nestedAdmission) {
            try await HostTestAdmission().withLease(mode: .standard, environment: heldCompileOnPrimary, waitSeconds: 0) { _ in }
        }

        // Non-host resource on same registry is allowed (e.g., project slot lease held before host admission).
        let heldSlotOnPrimary: [String: String] = [
            HostCompilationAdmission.homeEnvironmentKey: primary.registry.path,
            AgentLeasePaths.homeEnvironmentKey: primary.registry.path,
            ChildEnvironment.heldResourcesKey: "project:warm-slot-1",
        ]
        try await HostTestAdmission().withLease(mode: .performance, environment: heldSlotOnPrimary, waitSeconds: 0) { _ in }

        // Host resource held on a different registry does not block an isolated registry.
        let heldTestOnOther: [String: String] = [
            HostCompilationAdmission.homeEnvironmentKey: primary.registry.path,
            AgentLeasePaths.homeEnvironmentKey: other.registry.path,
            ChildEnvironment.heldResourcesKey: "host:test",
        ]
        try await HostCompilationAdmission().withLease(environment: heldTestOnOther, waitSeconds: 0) { _ in }
    }

    @Test func performanceTestWaitsForActiveCompilationAndStandardTestToFinish() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let compileOwner = try fixture.lock()
        try #require(try compileOwner.tryAcquire())
        defer { compileOwner.release() }
        let testOwner = try fixture.testLock(mode: .shared)
        try #require(try testOwner.tryAcquire())
        defer { testOwner.release() }

        let contendedResources = Mutex<[String]>([])
        let entered = Mutex(false)
        let task = Task {
            try await HostTestAdmission().withLease(
                mode: .performance,
                environment: fixture.environment,
                onContention: { lease, _ in
                    contendedResources.withLock { $0.append(lease.resource.value) }
                }
            ) { _ in
                entered.withLock { $0 = true }
            }
        }
        defer { task.cancel() }

        try await hostTestWaitUntil { contendedResources.withLock { $0.contains("host:compile") } }
        #expect(!entered.withLock { $0 })

        // Release compilation while a standard test is still active; performance must
        // acquire host:compile and keep waiting for host:test.
        compileOwner.release()
        try await hostTestWaitUntil { (try? !fixture.available()) == true }
        #expect(!entered.withLock { $0 })

        testOwner.release()
        try await task.value
        #expect(entered.withLock { $0 })
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func positiveTimeoutReleasesPartiallyAcquiredCompilationLock() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let testOwner = try fixture.testLock(mode: .shared)
        try #require(try testOwner.tryAcquire())
        defer { testOwner.release() }

        await #expect(throws: LeaseSetError.timedOut("host:test")) {
            try await HostTestAdmission().withLease(
                mode: .performance,
                environment: fixture.environment,
                waitSeconds: 0.05
            ) { _ in
                Issue.record("timed-out performance test entered execution")
            }
        }
        #expect(try fixture.available())
        #expect(try !fixture.testAvailable(mode: .exclusive))
        testOwner.release()
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func cancelledPerformanceWaitReleasesPartialCompilationLockWithoutUnlockingTestOwner() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let testOwner = try fixture.testLock(mode: .shared)
        try #require(try testOwner.tryAcquire())
        defer { testOwner.release() }

        let contended = Mutex(false)
        let task = Task {
            try await HostTestAdmission().withLease(
                mode: .performance,
                environment: fixture.environment,
                onContention: { lease, _ in
                    if lease.resource.value == "host:test" {
                        contended.withLock { $0 = true }
                    }
                }
            ) { _ in
                Issue.record("cancelled performance test entered execution")
            }
        }
        defer { task.cancel() }

        try await hostTestWaitUntil { contended.withLock { $0 } }
        #expect(try !fixture.available())
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try fixture.available())
        #expect(try !fixture.testAvailable(mode: .exclusive))
        testOwner.release()
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func operationFailureReleasesAdmission() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        await #expect(throws: CompilationFixture.Failure.expected) {
            try await HostTestAdmission().withLease(mode: .performance, environment: fixture.environment) { _ in
                #expect(try !fixture.available())
                #expect(try !fixture.testAvailable(mode: .shared))
                throw CompilationFixture.Failure.expected
            }
        }
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func cancellingSpawnedPerformanceRunReapsChildBeforeReleasingBothLocks() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let startedPID = Mutex<Int32?>(nil)
        let task = Task {
            try await HostTestAdmission().withLease(mode: .performance, environment: fixture.environment) { lease in
                try await SupervisedSubprocess.run(
                    executablePath: "/bin/sleep", arguments: ["/bin/sleep", "30"],
                    inheritedDescriptors: try lease.inheritedDescriptors(),
                    workingDirectory: fixture.directory.path,
                    teardownSequence: [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)],
                    onStart: { pid in startedPID.withLock { $0 = pid } }
                )
            }
        }
        defer { task.cancel() }
        try await hostTestWaitUntil { startedPID.withLock { $0 != nil } }
        let childPID = try #require(startedPID.withLock { $0 })
        #expect(try !fixture.available())
        #expect(try !fixture.testAvailable(mode: .shared))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(childPID, 0) == -1 && errno == ESRCH)
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func shellWrappersInteroperateWithSwiftAdmissionOnSharedRegistry() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let testWrapper = AgentBuildTestPaths.packageRoot.appendingPathComponent("Scripts/with-test-lease").path
        let compileWrapper = AgentBuildTestPaths.packageRoot.appendingPathComponent("Scripts/with-compilation-lease").path

        // 1. Swift compilation allows concurrent shell standard test, while shell performance times out.
        try await HostCompilationAdmission().withLease(environment: fixture.environment) { _ in
            let standardStatus = try runWrapper(testWrapper, arguments: ["--", "/usr/bin/true"], registry: fixture.registry.path)
            #expect(standardStatus == 0)

            let perfStatus = try runWrapper(
                testWrapper,
                arguments: ["--performance", "--wait-seconds", "0.05", "--", "/usr/bin/true"],
                registry: fixture.registry.path
            )
            #expect(perfStatus == 75)
        }

        // 2. Swift standard test blocks shell performance and releases partial compile lock after timeout.
        try await HostTestAdmission().withLease(mode: .standard, environment: fixture.environment) { _ in
            let perfStatus = try runWrapper(
                testWrapper,
                arguments: ["--performance", "--wait-seconds", "0.05", "--", "/usr/bin/true"],
                registry: fixture.registry.path
            )
            #expect(perfStatus == 75)
            #expect(try fixture.available())
        }

        // 3. Swift performance test blocks both shell compilation and shell standard test.
        try await HostTestAdmission().withLease(mode: .performance, environment: fixture.environment) { _ in
            let compileStatus = try runWrapper(
                compileWrapper,
                arguments: ["--wait-seconds", "0.05", "--", "/usr/bin/true"],
                registry: fixture.registry.path
            )
            #expect(compileStatus == 75)

            let standardStatus = try runWrapper(
                testWrapper,
                arguments: ["--wait-seconds", "0.05", "--", "/usr/bin/true"],
                registry: fixture.registry.path
            )
            #expect(standardStatus == 75)
        }

        // 4. After Swift releases, shell performance wrapper succeeds.
        let okPerfStatus = try runWrapper(
            testWrapper,
            arguments: ["--performance", "--wait-seconds", "1", "--", "/usr/bin/true"],
            registry: fixture.registry.path
        )
        #expect(okPerfStatus == 0)
        #expect(try fixture.available())
        #expect(try fixture.testAvailable(mode: .exclusive))
    }

    @Test func inheritedPerformanceDescriptorsOutliveKilledCoordinator() async throws {
        let fixture = try CompilationFixture()
        defer { fixture.remove() }
        let marker = fixture.directory.appendingPathComponent("perf-child.pid")
        let wrapper = AgentBuildTestPaths.packageRoot.appendingPathComponent("Scripts/with-test-lease").path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: wrapper)
        process.arguments = [
            "--performance", "--",
            "/bin/sh", "-c", "printf '%s' \"$$\" > \"$1\"; exec /bin/sleep 30", "fixture", marker.path,
        ]
        process.environment = wrapperEnvironment(registry: fixture.registry.path)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        try await hostTestWaitUntil { FileManager.default.fileExists(atPath: marker.path) }
        let rawPID = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try #require(Int32(rawPID))
        defer { _ = kill(childPID, SIGKILL) }

        #expect(kill(process.processIdentifier, SIGKILL) == 0)
        try await hostTestWaitUntil { !process.isRunning && kill(process.processIdentifier, 0) < 0 && errno == ESRCH }

        // Child still holds both exclusive host:compile and host:test descriptors.
        #expect(kill(childPID, 0) == 0)
        #expect(try !fixture.available())
        #expect(try !fixture.testAvailable(mode: .shared))
        #expect(try !fixture.testAvailable(mode: .exclusive))

        #expect(kill(childPID, SIGKILL) == 0)
        try await hostTestWaitUntil {
            (try? fixture.available()) == true && (try? fixture.testAvailable(mode: .exclusive)) == true
        }
    }
}

private func wrapperEnvironment(registry: String) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: ChildEnvironment.heldResourcesKey)
    environment.removeValue(forKey: AgentLeasePaths.homeEnvironmentKey)
    environment[HostCompilationAdmission.homeEnvironmentKey] = registry
    return environment
}

private func runWrapper(_ path: String, arguments: [String], registry: String) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = wrapperEnvironment(registry: registry)
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private func hostTestWaitUntil(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !predicate() {
        guard ContinuousClock.now < deadline else { throw CompilationFixture.Failure.expected }
        try await Task.sleep(for: .milliseconds(5))
    }
}
