import AgentLeaseCore
import Darwin
import Foundation

/// Values are borrowed for the duration of withPreparedSlot's operation.
public struct PreparedBuildSlot: Sendable {
    public let sourceDirectory: String
    public let derivedDataDirectory: String
    /// Append once to the adapter's literal xcodebuild arguments, including for split test plans.
    public let xcodebuildArguments: [String]
    public let sourceDirectoryDescriptor: Int32
    /// Retain all of these in the child, including the shared cache lease when enabled.
    public let leaseDescriptors: [Int32]
    public let syncSummary: BuildSlotSyncSummary
}

public enum BuildSlotSymlinkPolicy: Sendable {
    /// Require each link to resolve within the completed source mirror.
    case withinSource
    /// Reproduce the worktree's link text, including external and dangling targets.
    case preserveLiteral
}

public enum BuildSlotError: Error, Equatable, Sendable {
    case emptyKey
    case emptyPool
    case duplicateSlot(String)
    case invalidXcodeCachePath(String)
    case overlappingDirectories
    case unsupportedEntry(String)
    case changedInput(String)
    case incompatibleNames(String)
    case unresolvedSlotLink(String)
    case systemCall(String, Int32)
}

/// The adapter supplies a stable repository/profile key and a private storage directory.
/// Each key selects one persistent source mirror, DerivedData directory, and exclusive lease.
public struct WarmBuildSlot: Sendable {
    /// One shared compilation cache bound to this slot's retained pool.
    public struct CompilationCache: Sendable {
        public var directory: String { plan.directory }
        public let resource: String
        fileprivate let plan: XcodeCompilationCache

        fileprivate init(pool: RetainedArtifactDirectory, key: String) throws {
            plan = try XcodeCompilationCache(poolDirectory: pool.path, key: key)
            resource = plan.resource(in: pool)
        }
    }

    private let pool: RetainedArtifactDirectory
    private let name: String
    public let resource: String
    public let sourceDirectory: String
    public let derivedDataDirectory: String
    public let compilationCache: CompilationCache?
    /// The slot's -derivedDataPath and any opted-in cache settings. Planning has no side effects.
    public let xcodebuildArguments: [String]

    /// Observe the pool identity and derive the planned paths without creating a slot.
    public init(poolDirectory: String, key: String) throws {
        try self.init(poolDirectory: poolDirectory, key: key, compilationCacheKey: nil)
    }

    /// Use the same nonempty cache key across compatible slots in a pool. Keep the
    /// slot number in `key` only. Passing nil leaves Xcode's cache settings alone.
    public init(poolDirectory: String, key: String, compilationCacheKey: String?) throws {
        guard !key.isEmpty, compilationCacheKey?.isEmpty != true else { throw BuildSlotError.emptyKey }
        let pool = try RetainedArtifactDirectory(path: poolDirectory, requiredPermissions: 0o700)
        self.pool = pool
        name = "slot-" + CanonicalJSONDigest.digest(Data(key.utf8))
        resource = "build-slot:\(pool.fingerprint.device):\(pool.fingerprint.inode):\(name)"
        sourceDirectory = pool.path + "/" + name + "/src"
        derivedDataDirectory = pool.path + "/" + name + "/DerivedData"
        compilationCache = try compilationCacheKey.map { try CompilationCache(pool: pool, key: $0) }
        let settings = try compilationCache?.plan.xcodebuildArguments(
            sourceDirectory: sourceDirectory, derivedDataDirectory: derivedDataDirectory
        ) ?? []
        xcodebuildArguments = ["-derivedDataPath", derivedDataDirectory] + settings
    }

    public func withPreparedSlot<Result: Sendable>(
        worktree: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        waitSeconds: Double? = nil,
        symlinkPolicy: BuildSlotSymlinkPolicy = .withinSource,
        including: @Sendable (String) throws -> Bool,
        operation: @Sendable (PreparedBuildSlot) async throws -> Result
    ) async throws -> Result {
        let acquired = try await acquire(worktree: worktree, environment: environment) { waitSeconds }
        return try await acquired.withPreparedSlot(symlinkPolicy: symlinkPolicy, including: including, operation: operation)
    }

    func acquire(
        worktree: String,
        environment: [String: String],
        waitSeconds: () throws -> Double?
    ) async throws -> Acquisition {
        try pool.revalidate()
        let origin = try RetainedArtifactDirectory(path: worktree)
        guard !pool.containsDirectory(origin.fingerprint), !origin.containsDirectory(pool.fingerprint) else {
            throw BuildSlotError.overlappingDirectories
        }
        let registry = try AgentLeasePaths.open(selectedRoot: HostCompilationAdmission.selectedRoot(environment: environment))
        let runID = UUID().uuidString
        let resources = try ResourceSet(exclusive: [resource], shared: compilationCache.map { [$0.resource] } ?? [])
        let ownership = try await LeaseSet.acquire(resources, paths: registry,
                                                   waitSeconds: waitSeconds(), environment: environment) { lease in
            LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: runID,
                         coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                         label: lease.mode == .shared ? "Use Xcode compilation cache" : "Prepare and use build slot",
                         bead: nil, acquiredAt: RunRecord.timestamp())
        }
        return Acquisition(plan: self, origin: origin, ownership: ownership)
    }

    /// Once the lease is acquired, it can be consumed by exactly one preparation.
    struct Acquisition: ~Copyable, Sendable {
        fileprivate let plan: WarmBuildSlot
        fileprivate let origin: RetainedArtifactDirectory
        fileprivate let ownership: LeaseSet

        consuming func withPreparedSlot<Result: Sendable>(
            symlinkPolicy: BuildSlotSymlinkPolicy,
            including: @Sendable (String) throws -> Bool,
            operation: @Sendable (PreparedBuildSlot) async throws -> Result
        ) async throws -> Result {
            try await plan.prepare(origin: origin, ownership: ownership, symlinkPolicy: symlinkPolicy,
                                   including: including, operation: operation)
        }
    }

    private func prepare<Result: Sendable>(
        origin: RetainedArtifactDirectory,
        ownership: LeaseSet,
        symlinkPolicy: BuildSlotSymlinkPolicy,
        including: @Sendable (String) throws -> Bool,
        operation: @Sendable (PreparedBuildSlot) async throws -> Result
    ) async throws -> Result {
        defer { ownership.release() }
        try Task.checkCancellation()
        let cache = try compilationCache?.plan.prepare(in: pool)
        let slot = try Self.childDirectory(name, parent: pool)
        // A previous build may have made its source root read-only.
        try slot.withDirectory { parent in
            _ = try BuildSlotMirror.prepareEntry("src", at: parent, device: slot.fingerprint.device, directoryOnly: true)
        }
        let source = try Self.childDirectory("src", parent: slot)
        let derived = try Self.childDirectory("DerivedData", parent: slot)
        var mirror = BuildSlotMirror(device: source.fingerprint.device, worktree: origin.path, symlinkPolicy: symlinkPolicy)
        let cwd = try source.withDirectory { target in
            try origin.withDirectory { input in
                try mirror.sync(from: input, to: target, prefix: "", including: including)
            }
            try mirror.validateLinks(in: target)
            let descriptor = fcntl(target, F_DUPFD_CLOEXEC, 3)
            guard descriptor >= 0 else { throw BuildSlotError.systemCall("duplicate slot directory", errno) }
            return descriptor
        }
        defer { _ = close(cwd) }
        try await mirror.waitForTimestampIfNeeded()
        try origin.revalidate()
        try source.revalidate()
        try derived.revalidate()
        try cache?.revalidate()
        try Task.checkCancellation()
        return try await operation(PreparedBuildSlot(
            sourceDirectory: source.path, derivedDataDirectory: derived.path,
            xcodebuildArguments: xcodebuildArguments, sourceDirectoryDescriptor: cwd,
            leaseDescriptors: ownership.inheritedDescriptors, syncSummary: mirror.summary))
    }

    static func childDirectory(_ name: String, parent: RetainedArtifactDirectory) throws -> RetainedArtifactDirectory {
        try parent.withDirectory { descriptor in
            guard mkdirat(descriptor, name, 0o700) == 0 || errno == EEXIST else {
                throw BuildSlotError.systemCall("create " + name, errno)
            }
        }
        let child = try RetainedArtifactDirectory(path: parent.path + "/" + name, requiredPermissions: 0o700)
        try parent.revalidate()
        guard child.fingerprint.device == parent.fingerprint.device else { throw BuildSlotError.unsupportedEntry(child.path) }
        return child
    }
}
