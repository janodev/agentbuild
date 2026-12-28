import AgentBuildCore
import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension WarmBuildSlotTests {
    @Test func cachePlanningIsOptInAndPreservesBothTestPhases() throws {
        let f = try Fixture(poolName: "Agent's build slots")
        defer { f.base.remove() }
        let original = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot")
        let plan = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "../profile")
        let cache = try #require(plan.compilationCache)
        #expect(original.compilationCache == nil)
        #expect(original.xcodebuildArguments == ["-derivedDataPath", original.derivedDataDirectory])
        #expect(plan.resource == original.resource)
        #expect(plan.sourceDirectory == original.sourceDirectory)
        #expect(plan.derivedDataDirectory == original.derivedDataDirectory)
        #expect(URL(fileURLWithPath: cache.directory).deletingLastPathComponent().path == f.pool.path)
        #expect(!cache.directory.contains("../profile"))
        let other = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "other")
        #expect(other.compilationCache?.directory != cache.directory)
        #expect(other.compilationCache?.resource != cache.resource)
        #expect(throws: BuildSlotError.emptyKey) {
            try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "")
        }

        let args = plan.xcodebuildArguments
        #expect(Array(args.prefix(2)) == original.xcodebuildArguments)
        #expect(args.contains("COMPILATION_CACHE_ENABLE_CACHING=YES"))
        #expect(args.contains("COMPILATION_CACHE_CAS_PATH=\(cache.directory)"))
        for language in ["SWIFT", "CLANG"] {
            #expect(args.contains("\(language)_ENABLE_PREFIX_MAPPING=YES"))
            #expect(args.contains("\(language)_ENABLE_PROJECT_PREFIX_MAPPING=YES"))
            let mappings = try #require(args.first { $0.hasPrefix("\(language)_OTHER_PREFIX_MAPPINGS=") })
            #expect(mappings.contains("$(inherited)"))
            #expect(mappings.contains("\"\(plan.sourceDirectory)=/^wt\""))
            #expect(mappings.contains("\"\(plan.derivedDataDirectory)=/^dd\""))
            if f.pool.path.hasPrefix("/private/var/") || f.pool.path.hasPrefix("/private/tmp/") {
                let count = "/private".count
                #expect(mappings.contains("\"\(plan.sourceDirectory.dropFirst(count))=/^wt\""))
                #expect(mappings.contains("\"\(plan.derivedDataDirectory.dropFirst(count))=/^dd\""))
            }
        }
        let split = try XcodeExecutionPlan(arguments: ["test"] + args)
        #expect(split.phases.map(\.arguments) == [["build-for-testing"] + args, ["test-without-building"] + args])
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.pool.path).isEmpty)
    }

    @Test(arguments: ["a=b", "$(CONFIGURATION)", "line\nbreak", "a\"b", "a\\b"])
    func ambiguousCachePathsFailOnlyWhenEnabled(_ name: String) throws {
        let f = try Fixture(poolName: name)
        defer { f.base.remove() }
        _ = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot")
        #expect(throws: BuildSlotError.invalidXcodeCachePath(f.pool.path)) {
            try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "profile")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.pool.path).isEmpty)
    }

    @Test func compatibleSlotsShareOnlyTheCompilationCache() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let first = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one", compilationCacheKey: "profile")
        let second = try WarmBuildSlot(poolDirectory: f.pool.path, key: "two", compilationCacheKey: "profile")
        let cache = try #require(first.compilationCache)
        #expect(second.compilationCache?.directory == cache.directory)
        #expect(second.compilationCache?.resource == cache.resource)
        try await f.use(f.a, key: "one", cacheKey: "profile") { slot in
            #expect(slot.xcodebuildArguments == first.xcodebuildArguments)
            #expect(slot.leaseDescriptors.count == 2)
            #expect(try f.base.available())
            let attributes = try FileManager.default.attributesOfItem(atPath: cache.directory)
            #expect(attributes[.posixPermissions] as? Int == 0o700)
            let sentinel = URL(fileURLWithPath: cache.directory).appendingPathComponent("sentinel")
            try Data("shared".utf8).write(to: sentinel)
            await #expect(throws: LeaseSetError.self) {
                try await f.use(f.b, key: "one") { _ in Issue.record("Bypassed the active slot's lease") }
            }
            try await f.use(f.b, key: "two", cacheKey: "profile") { other async throws -> Void in
                #expect(other.sourceDirectory != slot.sourceDirectory)
                #expect(other.derivedDataDirectory != slot.derivedDataDirectory)
                #expect(other.xcodebuildArguments == second.xcodebuildArguments)
                #expect(try Data(contentsOf: sentinel) == Data("shared".utf8))
            }
        }
        let cleanup = try FileLock(resource: ResourceName(cache.resource), paths: f.base.paths)
        defer { cleanup.release() }
        try #require(try cleanup.tryAcquire())
        await #expect(throws: LeaseSetError.self) {
            try await f.use(f.b, key: "two", cacheKey: "profile") { _ in Issue.record("Bypassed cache maintenance") }
        }
        try await f.use(f.b, key: "two", cacheKey: "other") { _ in }
    }

    @Test func retainedDescriptorsProtectCacheUntilChildRetirement() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let plan = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "shared")
        let cache = try #require(plan.compilationCache)
        let cleanup = try FileLock(resource: ResourceName(cache.resource), paths: f.base.paths)
        defer { cleanup.release() }
        let descriptors = try await f.use(f.a, key: "slot", cacheKey: "shared") { slot in
            slot.leaseDescriptors.map { fcntl($0, F_DUPFD_CLOEXEC, 3) }
        }
        do {
            defer { for descriptor in descriptors where descriptor >= 0 { _ = close(descriptor) } }
            try #require(descriptors.count == 2 && descriptors.allSatisfy { $0 >= 0 })
            #expect(try !cleanup.tryAcquire())
        }
        #expect(try cleanup.tryAcquire())
    }

    @Test func cacheDirectoryRejectsSymlinkAndUnsafePermissionsBeforeHandoff() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let plan = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one", compilationCacheKey: "cache")
        let path = try #require(plan.compilationCache?.directory)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: f.b.path)
        await #expect(throws: RetainedArtifactError.unsafeDirectory) {
            try await f.use(f.a, key: "one", cacheKey: "cache") { _ in Issue.record("Followed a symlink") }
        }
        try FileManager.default.removeItem(atPath: path)
        try #require(mkdir(path, 0o700) == 0)
        try #require(chmod(path, 0o755) == 0)
        await #expect(throws: RetainedArtifactError.unsafeDirectory) {
            try await f.use(f.a, key: "one", cacheKey: "cache") { _ in Issue.record("Used a nonprivate store") }
        }
        try #require(chmod(path, 0o700) == 0)
        try await f.use(f.a, key: "one", cacheKey: "cache") { _ in }
    }

    @Test func replacingCacheDuringMirrorSyncPreventsHandoff() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        try Data().write(to: f.a.appendingPathComponent("input"))
        let plan = try WarmBuildSlot(poolDirectory: f.pool.path, key: "slot", compilationCacheKey: "profile")
        let path = try #require(plan.compilationCache?.directory)
        await #expect(throws: RetainedArtifactError.directoryChanged) {
            try await plan.withPreparedSlot(worktree: f.a.path, environment: f.base.environment, including: { _ in
                try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                return true
            }) { _ in Issue.record("Used a different cache directory from the one prepared") }
        }
        try await f.use(f.a, key: "slot", cacheKey: "profile") { _ in }
    }
}

extension WarmBuildSlotTests {
    @Test func standaloneCacheMapsNestedDerivedDataBeforeItsCheckoutWithoutWriting() throws {
        let cache = try XcodeCompilationCache(poolDirectory: "/private/tmp/unused pool", key: "shared")
        let root = "/private/tmp/Agent's checkout"
        let derived = root + "/DerivedData/profile"
        let settings = try cache.xcodebuildArguments(sourceDirectory: root, derivedDataDirectory: derived)
        let maps = #"$(inherited) "\#(derived)=/^dd" "/tmp/Agent's checkout/DerivedData/profile=/^dd" "\#(root)=/^wt" "/tmp/Agent's checkout=/^wt""#
        #expect(settings.count == 8)
        #expect(settings.contains("COMPILATION_CACHE_CAS_PATH=\(cache.directory)"))
        #expect(settings.contains("SWIFT_OTHER_PREFIX_MAPPINGS=\(maps)"))
        #expect(settings.contains("CLANG_OTHER_PREFIX_MAPPINGS=\(maps)"))
        #expect(!settings.contains("-derivedDataPath"))
        #expect(throws: BuildSlotError.overlappingDirectories) {
            try cache.xcodebuildArguments(sourceDirectory: root, derivedDataDirectory: root)
        }
    }

    @Test(arguments: ["", "relative", "/", "/tmp/../other", "/tmp//bad", "/tmp/bad/", "/tmp/a=b", "/tmp/$ROOT", "/a\nb"])
    func standaloneCacheRejectsAmbiguousInputPaths(_ invalid: String) throws {
        let cache = try XcodeCompilationCache(poolDirectory: "/private/tmp/pool", key: "safe")
        let error = BuildSlotError.invalidXcodeCachePath(invalid)
        #expect(throws: error) { try XcodeCompilationCache(poolDirectory: invalid, key: "safe") }
        #expect(throws: error) { try cache.xcodebuildArguments(sourceDirectory: invalid, derivedDataDirectory: "/dd") }
        #expect(throws: error) { try cache.xcodebuildArguments(sourceDirectory: "/src", derivedDataDirectory: invalid) }
    }

    @Test func standaloneCacheAndSlotShareCustodyWithoutSharingDerivedData() async throws {
        let f = try Fixture()
        defer { f.base.remove() }
        let cache = try XcodeCompilationCache(poolDirectory: f.pool.path, key: "profile")
        let slot = try WarmBuildSlot(poolDirectory: f.pool.path, key: "one", compilationCacheKey: "profile")
        let resource = try cache.resourceName()
        #expect(resource == slot.compilationCache?.resource)
        #expect(cache.directory == slot.compilationCache?.directory)
        #expect(!FileManager.default.fileExists(atPath: cache.directory))
        let cleanup = try FileLock(resource: ResourceName(resource), paths: f.base.paths)
        defer { cleanup.release() }
        try #require(try cleanup.tryAcquire())
        await #expect(throws: LeaseSetError.self) {
            try await cache.withPreparedCache(environment: f.base.environment, waitSeconds: 0) { _, _ in
                Issue.record("Used a store while maintenance owned it")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: cache.directory))
        cleanup.release()
        let child = try await cache.withPreparedCache(environment: f.base.environment, waitSeconds: 0) { directory, fds in
            #expect(directory.path == cache.directory)
            #expect(try f.base.available())
            try #require(fds.count == 1)
            #expect(!FileManager.default.fileExists(atPath: slot.derivedDataDirectory))
            try await f.use(f.a, key: "one", cacheKey: "profile") { prepared in
                #expect(prepared.xcodebuildArguments.contains("COMPILATION_CACHE_CAS_PATH=\(cache.directory)"))
            }
            try directory.revalidate()
            return fcntl(fds[0], F_DUPFD_CLOEXEC, 3)
        }
        try #require(child >= 0)
        let maintenance = try FileLock(resource: ResourceName(resource), paths: f.base.paths)
        defer { maintenance.release() }
        #expect(try !maintenance.tryAcquire())
        #expect(close(child) == 0)
        #expect(try maintenance.tryAcquire())
    }
}
