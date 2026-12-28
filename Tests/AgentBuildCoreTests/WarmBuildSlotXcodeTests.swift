import AgentBuildCore
import AgentBuildTestSupport
import AgentLeaseCore
import Foundation
import Testing

extension WarmBuildSlotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTBUILD_TEST_XCODE_SLOT"] == "1"))
    func xcodeReusesUnchangedInputsAndBuildsCorrectProductAfterSwitching() async throws {
        let fixture = try Fixture()
        defer { fixture.base.remove() }
        let manifest = """
            // swift-tools-version: 6.4
            import PackageDescription
            let package = Package(name: "SlotProbe", platforms: [.macOS("27.0")], targets: [.executableTarget(name: "SlotProbe")])
            """
        let main = "Sources/SlotProbe/main.swift"
        let fixedDate = Date(timeIntervalSince1970: 1_000_000)
        for root in [fixture.a, fixture.b] {
            try manifest.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/SlotProbe"),
                                                    withIntermediateDirectories: true)
            let file = root.appendingPathComponent(main)
            try Data("print(\"A\")".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: file.path)
        }
        for (index, root) in [fixture.a, fixture.b, fixture.b, fixture.a].enumerated() {
            if index == 2 {
                let file = root.appendingPathComponent(main)
                try Data("print(\"B\")".utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: file.path)
            }
            try await fixture.use(root) { slot in
                let log = try await fixture.buildProbe(slot, expected: index == 2 ? "B" : "A")
                let compiled = log.split(separator: "\n").contains { $0.hasPrefix("SwiftCompile ") }
                #expect(compiled == (index != 1))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTBUILD_TEST_XCODE_SLOT"] == "1"))
    func xcodeReplaysSwiftAndClangAcrossSlotsAndAfterRevertingAnEdit() async throws {
        let fixture = try Fixture(poolName: "Shared slots")
        defer { fixture.base.remove() }
        let manifest = """
            // swift-tools-version: 6.4
            import PackageDescription
            let package = Package(
                name: "SlotProbe", platforms: [.macOS("27.0")],
                dependencies: [.package(path: "../DerivedData/ProbePackage")],
                targets: [.executableTarget(name: "SlotProbe", dependencies: [
                    .product(name: "ProbeC", package: "ProbePackage"),
                ])]
            )
            """
        let main = "Sources/SlotProbe/main.swift"
        for root in [fixture.a, fixture.b] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/SlotProbe"),
                                                    withIntermediateDirectories: true)
            try Data(manifest.utf8).write(to: root.appendingPathComponent("Package.swift"))
            try Data("import ProbeC\nprint(\"A\", value())".utf8).write(to: root.appendingPathComponent(main))
        }

        func build(_ tree: URL, key: String, expected: String) async throws -> String {
            try await fixture.use(tree, key: key, cacheKey: "profile") { slot in
                try fixture.seedDependency(in: slot)
                return try await fixture.buildProbe(slot, expected: expected,
                                                    settings: ["COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES"])
            }
        }

        let cold = try await build(fixture.a, key: "one", expected: "A 71")
        #expect(cold.contains("Replay cache miss (in target 'SlotProbe"))
        #expect(cold.split(separator: "\n").contains {
            $0.contains("cache miss: llvmcas://") && $0.contains("in target 'ProbeC'")
        })
        let fresh = try await build(fixture.b, key: "two", expected: "A 71")
        #expect(fresh.contains("Replay cache hit (in target 'SlotProbe"))
        #expect(fresh.split(separator: "\n").contains {
            $0.contains("replayed cache hit: llvmcas://") && $0.contains("in target 'ProbeC'")
        })
        let unchanged = try await build(fixture.a, key: "two", expected: "A 71")
        #expect(!unchanged.split(separator: "\n").contains { $0.hasPrefix("SwiftCompile ") || $0.hasPrefix("CompileC ") })

        try Data("import ProbeC\nprint(\"B\", value())".utf8).write(to: fixture.b.appendingPathComponent(main))
        let edit = try await build(fixture.b, key: "two", expected: "B 71")
        #expect(edit.contains("Replay cache miss (in target 'SlotProbe"))
        let restored = try await build(fixture.a, key: "two", expected: "A 71")
        #expect(restored.contains("Replay cache hit (in target 'SlotProbe"))
    }
}

private extension WarmBuildSlotTests.Fixture {
    // Model a dependency checkout under DerivedData without network access. Its Clang
    // invocation refers to the source root, and Swift imports its module from DerivedData.
    func seedDependency(in slot: PreparedBuildSlot) throws {
        let package = URL(fileURLWithPath: slot.derivedDataDirectory).appendingPathComponent("ProbePackage")
        guard !FileManager.default.fileExists(atPath: package.path) else { return }
        let manifest = """
            // swift-tools-version: 6.4
            import PackageDescription
            let package = Package(
                name: "ProbePackage", platforms: [.macOS("27.0")],
                products: [.library(name: "ProbeC", targets: ["ProbeC"])],
                targets: [.target(name: "ProbeC")]
            )
            """
        let sources = package.appendingPathComponent("Sources/ProbeC")
        try FileManager.default.createDirectory(at: sources.appendingPathComponent("include"), withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: package.appendingPathComponent("Package.swift"))
        try Data("int value(void);".utf8).write(to: sources.appendingPathComponent("include/ProbeC.h"))
        let code = "#include \"ProbeC.h\"\nint value(void) { return 71; }"
        try Data(code.utf8).write(to: sources.appendingPathComponent("value.c"))
    }

    func buildProbe(_ slot: PreparedBuildSlot, expected: String, settings: [String] = []) async throws -> String {
        let arguments = [
            "-scheme", "SlotProbe", "-destination", "platform=macOS", "-configuration", "Debug",
            "build", "CODE_SIGNING_ALLOWED=NO",
        ] + slot.xcodebuildArguments + settings
        let phase = try await HostCompilationAdmission().withLease { lease in
            try await CapturedNativePhaseRunner().run(
                helperExecutable: AgentBuildTestPaths.packageRoot.appendingPathComponent(".build/debug/agentbuild").path,
                command: DarwinWorkloadCommand(executable: "/usr/bin/xcodebuild", arguments: arguments,
                                               workingDirectory: slot.sourceDirectory),
                retainedLockDescriptors: slot.leaseDescriptors + lease.inheritedDescriptors(),
                nativeWorkingDirectoryDescriptor: slot.sourceDirectoryDescriptor,
                artifactRoot: base.directory.path + "/logs")
        }
        let log = try String(contentsOfFile: phase.rawCapture.combined.path, encoding: .utf8)
        try #require(phase.observation.termination == RunTermination(kind: .exit, value: 0),
                     Comment(rawValue: String(log.suffix(4000))))
        try #require(phase.observation.failures.isEmpty)
        let product = slot.derivedDataDirectory + "/Build/Products/Debug/SlotProbe"
        let output = try await RepositoryCommandCapture().capture(
            arguments: [product], workingDirectory: slot.sourceDirectory, environment: [:])
        #expect(String(decoding: output, as: UTF8.self) == expected + "\n")
        return log
    }
}
