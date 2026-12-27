import AgentBuildCore
import AgentBuildTestSupport
import AgentLeaseCore
import Darwin
import Foundation
import Testing

@Suite("Managed CLI signal and argument contracts")
struct ManagedCLITests {
    @Test("The AgentLease CLI can promote one already waiting managed command ahead of high work",
          arguments: [false, true])
    func runNextManagedCommand(performance: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.leaseHome.path)
        let holder = try FileLock(resource: ResourceName(performance ? "host:compile" : "fixture:work"), paths: paths)
        try #require(try holder.tryAcquire())
        defer { holder.release() }
        let order = f.directory.appendingPathComponent("order")
        let folder = f.leaseHome.appendingPathComponent("waits")
        var commands: [Process] = []
        defer { commands.forEach { f.stop($0) } }
        var targetID: String?
        for level in ["high", "normal"] {
            let args = ["-c", "echo \"$1\" >> \"$2\"", "sh", level, order.path]
            let child = performance ? f.performanceProcess(arguments: args) : f.process(arguments: args)
            child.arguments?.insert(contentsOf: ["--priority", level], at: 1)
            child.environment?["AGENTLEASE_COMPILE_HOME"] = f.leaseHome.path
            child.standardOutput = FileHandle.nullDevice
            try child.run()
            commands.append(child)
            try await cliWaitUntil {
                let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                targetID = (files ?? []).compactMap { WaitRecord.live(at: $0.path) }.first {
                    $0.coordinatorPID == child.processIdentifier && $0.priority?.rawValue == level
                }?.id
                return targetID != nil
            }
        }

        let promote = Process()
        promote.executableURL = URL(filePath: "/usr/bin/env")
        promote.arguments = ["agentlease", "promote", try #require(targetID)]
        promote.environment = ProcessInfo.processInfo.environment.merging([
            AgentLeasePaths.homeEnvironmentKey: f.leaseHome.path
        ]) { _, registry in registry }
        promote.standardError = FileHandle.nullDevice
        try promote.run()
        defer { f.stop(promote) }
        try await cliWaitUntil { !promote.isRunning }
        try #require(promote.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: order.path))
        holder.release()
        try await cliWaitUntil { commands.allSatisfy { !$0.isRunning } }
        #expect(commands.map(\.terminationStatus) == [0, 0])
        #expect(try String(contentsOf: order, encoding: .utf8) == "normal\nhigh\n")
    }

    @Test("An adapter's filtered child can finish while a high request waits for the adapter")
    func outerLeaseSurvivesFiltering() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.leaseHome.path)
        let outer = try await LeaseSet.acquire(ResourceSet(["adapter:slot"]), paths: paths, waitSeconds: 2) { lease in
            LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: "parent",
                         coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                         label: nil, bead: nil, acquiredAt: RunRecord.timestamp())
        }
        defer { outer.release() }
        let high = f.process(arguments: ["-c", "true"])
        high.arguments?.insert(contentsOf: ["--priority", "high", "--resource", "adapter:slot"], at: 1)
        high.standardOutput = FileHandle.nullDevice
        try high.run()
        defer { f.stop(high) }
        let folder = f.leaseHome.appendingPathComponent("waits")
        try await cliWaitUntil {
            let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            return (files ?? []).compactMap { WaitRecord.live(at: $0.path) }.contains {
                $0.coordinatorPID == high.processIdentifier && $0.current?.resource.value == "adapter:slot"
            }
        }
        // The adapter waits for this child. It passes no descriptor or immediate
        // held-resource marker. Only the filtered environment carries the dependency.
        let child = f.process(arguments: ["-c", "true"])
        child.arguments?.insert(contentsOf: ["--wait-seconds", "0"], at: 1)
        child.environment = try ChildEnvironmentPolicy.inheritedEnvironment(from: [
            AgentLeasePaths.homeEnvironmentKey: paths.rootPath, LeasePriority.environmentKey: "normal"
        ])
        #expect(child.environment?[ChildEnvironment.heldResourcesKey] == nil)
        #expect(child.environment?[LeasePriority.environmentKey] == "normal")
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { f.stop(child) }
        try await cliWaitUntil { !child.isRunning }
        #expect(child.terminationStatus == 0)
        #expect(high.isRunning)
        outer.release()
        try await cliWaitUntil { !high.isRunning }
        #expect(high.terminationStatus == 0)
    }

    @Test(arguments: [false, true])
    func prioritySurvivesCLIAndManagedExecution(performance: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.leaseHome.path)
        let holder = try FileLock(resource: ResourceName(performance ? "host:compile" : "fixture:work"), paths: paths)
        try #require(try holder.tryAcquire())
        defer { holder.release() }
        let folder = f.leaseHome.appendingPathComponent("waits")
        for (option, env, expected) in [(nil, nil, performance ? "high" : "normal"),
                                        ("normal", "high", "normal"), ("high", "invalid", "high"),
                                        (nil, "high", "high")] as [(String?, String?, String)] {
            let process = performance ? f.performanceProcess(arguments: ["-c", "true"]) : f.process(arguments: ["-c", "true"])
            process.environment?["AGENTLEASE_COMPILE_HOME"] = f.leaseHome.path
            process.environment?["AGENTLEASE_PRIORITY"] = env
            if let option { process.arguments?.insert(contentsOf: ["--priority", option], at: 1) }
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            defer { f.stop(process) }
            try await cliWaitUntil {
                let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                return (files ?? []).compactMap { WaitRecord.live(at: $0.path) }.contains {
                    $0.coordinatorPID == process.processIdentifier && $0.priority?.rawValue == expected
                }
            }
        }
        let bad = performance ? f.performanceProcess(arguments: ["-c", "true"]) : f.process(arguments: ["-c", "true"])
        bad.environment?["AGENTLEASE_COMPILE_HOME"] = f.leaseHome.path
        bad.environment?["AGENTLEASE_PRIORITY"] = "urgent"
        try bad.run()
        defer { f.stop(bad) }
        try await cliWaitUntil { !bad.isRunning }
        #expect(bad.terminationStatus == 64)
    }

    @Test func unsafeArtifactSetupIsADriverFailureWithoutLaunching() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.artifacts, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o777])
        let marker = fixture.directory.appendingPathComponent("launched")
        let process = fixture.process(arguments: ["-c", "touch \"$1\"", "fixture", marker.path])
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { !process.isRunning }
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 70)
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        let diagnostic = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(diagnostic.contains("Execution failed"))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func terminationSignalPublishesMatchingStatusAfterReaping() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let marker = fixture.directory.appendingPathComponent("child.pid")
        let process = fixture.process(arguments: [
            "-c", "printf '%s' \"$$\" > \"$1\"; exec /bin/sleep 30", "fixture", marker.path,
        ])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { FileManager.default.fileExists(atPath: marker.path) }
        let child = try #require(Int32(try String(contentsOf: marker, encoding: .utf8)))
        defer { _ = kill(child, SIGKILL) }
        #expect(try !fixture.available())

        #expect(kill(process.processIdentifier, SIGTERM) == 0)
        try await cliWaitUntil { !process.isRunning }
        let report = try fixture.report(output)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + SIGTERM)
        #expect(report.receivedSignal == SIGTERM)
        #expect(report.exitCode == process.terminationStatus)
        #expect(report.state == .cancelled)
        #expect(report.childPID == child)
        #expect(report.termination == nil)
        #expect(kill(child, 0) == -1 && errno == ESRCH)
        #expect(try fixture.available())
        let record = try fixture.record(report)
        #expect(record.receivedSignal == SIGTERM)
    }

    @Test func interruptDuringAdmissionPublishesCancellationWithoutAChild() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let owner = try fixture.lock()
        #expect(try owner.tryAcquire())
        defer { owner.release() }
        let marker = fixture.directory.appendingPathComponent("launched")
        let process = fixture.process(arguments: ["-c", "touch \"$1\"", "fixture", marker.path])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { try fixture.hasAcquiringManifest() }

        #expect(kill(process.processIdentifier, SIGINT) == 0)
        try await cliWaitUntil { !process.isRunning }
        let report = try fixture.report(output)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + SIGINT)
        #expect(report.receivedSignal == SIGINT)
        #expect(report.exitCode == process.terminationStatus)
        #expect(report.state == .cancelled)
        #expect(report.childPID == nil)
        #expect(report.termination == nil)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try !fixture.available())
        owner.release()
        #expect(try fixture.available())
        #expect(try fixture.record(report).receivedSignal == SIGINT)
    }

    @Test func passthroughKeepsLaterTerminatorsAndShellCharactersLiteral() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let literal = "$(false) space ' quote"
        let process = fixture.process(arguments: [
            "-c", "printf '%s|%s' \"$1\" \"$2\"", "fixture", "--", literal,
        ])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { !process.isRunning }
        let report = try fixture.report(output)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        #expect(report.exitCode == 0)
        #expect(report.state == .completed)
        #expect(report.receivedSignal == nil)
        #expect(try String(contentsOfFile: report.standardOutputPath, encoding: .utf8) == "--|\(literal)")
        #expect(try fixture.available())
    }

    @Test func sharedOptionJoinsAnExistingReaderWithoutAdmittingAnExclusiveOwner() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let owner = try fixture.lock(mode: .shared)
        #expect(try owner.tryAcquire())
        defer { owner.release() }
        #expect(try !fixture.available())

        let process = fixture.process(arguments: ["-c", "printf shared"], resourceOption: "--shared-resource")
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { !process.isRunning }
        let report = try fixture.report(output)
        let expectedLeases = [ResourceLease(resource: try ResourceName("fixture:work"), mode: .shared)]
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        #expect(report.exitCode == 0)
        #expect(report.state == .completed)
        #expect(report.resources == expectedLeases)
        #expect(try fixture.record(report).resourceLeases == expectedLeases)
        #expect(try String(contentsOfFile: report.standardOutputPath, encoding: .utf8) == "shared")
        #expect(try !fixture.available())
        owner.release()
        #expect(try fixture.available())
    }

    @Test func performanceTestSubcommandUsesHostRegistryAndAcquiresExclusiveCompileAndTestLeases() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let ignoredCheckoutRegistry = fixture.directory.appendingPathComponent("ignored-checkout-leases")

        let process = fixture.performanceProcess(
            arguments: ["-c", "printf '%s' \"$AGENTLEASE_HELD_RESOURCES\""],
            extraEnvironment: [
                HostCompilationAdmission.homeEnvironmentKey: fixture.leaseHome.path,
                AgentLeasePaths.homeEnvironmentKey: ignoredCheckoutRegistry.path,
            ]
        )
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { !process.isRunning }

        let report = try fixture.report(output)
        let expectedLeases = [
            ResourceLease(resource: try ResourceName(HostCompilationAdmission.resource), mode: .exclusive),
            ResourceLease(resource: try ResourceName(HostTestAdmission.resource), mode: .exclusive),
        ]
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        #expect(report.exitCode == 0)
        #expect(report.state == .completed)
        #expect(report.resources == expectedLeases)
        #expect(try fixture.record(report).resourceLeases == expectedLeases)
        #expect(try String(contentsOfFile: report.standardOutputPath, encoding: .utf8) == "host:compile,host:test")
        #expect(!FileManager.default.fileExists(atPath: ignoredCheckoutRegistry.path))
    }

    @Test func performanceTestSubcommandTimesOutWhenSharedTestLeaseIsHeldAndReleasesCompileLock() async throws {
        let fixture = try CLIFixture()
        defer { fixture.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: fixture.leaseHome.path)
        let testOwner = try FileLock(resource: ResourceName(HostTestAdmission.resource), mode: .shared, paths: paths)
        #expect(try testOwner.tryAcquire())
        defer { testOwner.release() }

        let process = fixture.performanceProcess(
            arguments: ["-c", "printf should-not-run"],
            waitSeconds: "0.05",
            extraEnvironment: [HostCompilationAdmission.homeEnvironmentKey: fixture.leaseHome.path]
        )
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { fixture.stop(process) }
        try await cliWaitUntil { !process.isRunning }

        let report = try fixture.report(output)
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 75)
        #expect(report.exitCode == 75)
        #expect(report.failure?.kind == .acquisitionTimeout)

        let compileProbe = try FileLock(resource: ResourceName(HostCompilationAdmission.resource), mode: .exclusive, paths: paths)
        defer { compileProbe.release() }
        #expect(try compileProbe.tryAcquire())
    }
}

private struct CLIFixture {
    let directory: URL
    var leaseHome: URL { directory.appendingPathComponent("leases") }
    var artifacts: URL { directory.appendingPathComponent("artifacts") }

    init() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var canonical = [CChar](repeating: 0, count: Int(PATH_MAX))
        try #require(realpath(temporary.path, &canonical) != nil)
        let path = String(decoding: canonical.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        directory = URL(fileURLWithPath: path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func process(arguments: [String], resourceOption: String = "--resource") -> Process {
        let executable = AgentBuildTestPaths.packageRoot.appendingPathComponent(".build/debug/agentbuild")
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "run", "--json", resourceOption, "fixture:work", "--lease-home", leaseHome.path,
            "--artifacts-root", artifacts.path, "--working-directory", directory.path,
            "--", "/bin/sh",
        ] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: ChildEnvironment.heldResourcesKey)
        process.environment = environment
        process.standardError = FileHandle.nullDevice
        return process
    }

    func performanceProcess(
        arguments: [String],
        waitSeconds: String? = nil,
        extraEnvironment: [String: String] = [:]
    ) -> Process {
        let executable = AgentBuildTestPaths.packageRoot.appendingPathComponent(".build/debug/agentbuild")
        let process = Process()
        process.executableURL = executable
        var cliArguments = [
            "performance-test", "--json",
            "--artifacts-root", artifacts.path, "--working-directory", directory.path,
        ]
        if let waitSeconds {
            cliArguments += ["--wait-seconds", waitSeconds]
        }
        cliArguments += ["--", "/bin/sh"] + arguments
        process.arguments = cliArguments
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: ChildEnvironment.heldResourcesKey)
        environment.removeValue(forKey: AgentLeasePaths.homeEnvironmentKey)
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        process.standardError = FileHandle.nullDevice
        return process
    }

    func stop(_ process: Process) {
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            let deadline = ContinuousClock().now.advanced(by: .seconds(5))
            while process.isRunning, ContinuousClock().now < deadline { usleep(10_000) }
            #expect(!process.isRunning, "Fixture process must retire within five seconds.")
        }
    }

    func report(_ output: Pipe) throws -> ManagedExecutionReport {
        try JSONDecoder().decode(ManagedExecutionReport.self, from: output.fileHandleForReading.readDataToEndOfFile())
    }

    func record(_ report: ManagedExecutionReport) throws -> RunRecord {
        try JSONDecoder().decode(RunRecord.self, from: Data(contentsOf: leaseHome.appendingPathComponent("runs/\(report.runID).json")))
    }

    func hasAcquiringManifest() throws -> Bool {
        guard FileManager.default.fileExists(atPath: artifacts.path) else { return false }
        for session in try FileManager.default.contentsOfDirectory(at: artifacts, includingPropertiesForKeys: nil) {
            let manifest = session.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            let report = try JSONDecoder().decode(ManagedExecutionReport.self, from: Data(contentsOf: manifest))
            if report.state == .acquiring { return true }
        }
        return false
    }

    func lock(mode: LeaseMode = .exclusive) throws -> FileLock {
        try FileLock(resource: ResourceName("fixture:work"), mode: mode,
                     paths: AgentLeasePaths.open(selectedRoot: leaseHome.path))
    }

    func available() throws -> Bool {
        let probe = try lock()
        defer { probe.release() }
        return try probe.tryAcquire()
    }
}

private enum CLIFixtureError: Error { case deadline }

private func cliWaitUntil(_ condition: () throws -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while clock.now < deadline {
        if try condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CLIFixtureError.deadline
}
