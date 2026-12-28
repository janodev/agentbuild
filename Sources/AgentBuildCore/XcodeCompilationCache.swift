import AgentLeaseCore
import Darwin
import Foundation

/// A shared compiler store for adapters that own their own source and DerivedData paths.
/// Planning does not open or create directories. Use one key per compatible trust domain.
public struct XcodeCompilationCache: Equatable, Sendable {
    public let directory: String
    private let poolDirectory: String
    private let name: String

    public init(poolDirectory: String, key: String) throws {
        guard !key.isEmpty else { throw BuildSlotError.emptyKey }
        try Self.validate(poolDirectory)
        self.poolDirectory = poolDirectory
        name = "cas-" + CanonicalJSONDigest.digest(Data(key.utf8)) + ".noindex"
        directory = poolDirectory + "/" + name
    }

    /// Build settings only. Pass the same DerivedData directory to -derivedDataPath.
    public func xcodebuildArguments(sourceDirectory: String, derivedDataDirectory: String) throws -> [String] {
        try Self.validate(sourceDirectory)
        try Self.validate(derivedDataDirectory)
        guard sourceDirectory != derivedDataDirectory else { throw BuildSlotError.overlappingDirectories }
        // A checkout can contain DerivedData. Map the more specific root first.
        let roots = [(sourceDirectory, "/^wt"), (derivedDataDirectory, "/^dd")]
            .sorted { $0.0.utf8.count > $1.0.utf8.count }
        let mappings = (["$(inherited)"] + roots.flatMap { Self.mappings($0.0, to: $0.1) }).joined(separator: " ")
        return [
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "COMPILATION_CACHE_CAS_PATH=\(directory)",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "SWIFT_OTHER_PREFIX_MAPPINGS=\(mappings)",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_OTHER_PREFIX_MAPPINGS=\(mappings)",
        ]
    }

    /// Resolve the existing pool's identity. Maintenance takes this resource exclusively
    /// in the host registry and must confirm the same pool before removing the store.
    public func resourceName() throws -> String {
        try resource(in: RetainedArtifactDirectory(path: poolDirectory))
    }

    /// Acquire before host compilation admission. Pass all lease descriptors to the
    /// supervised child and revalidate the retained directory after any host wait.
    public func withPreparedCache<Result: Sendable>(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        waitSeconds: Double? = nil,
        operation: @Sendable (RetainedArtifactDirectory, [Int32]) async throws -> Result
    ) async throws -> Result {
        let pool = try RetainedArtifactDirectory(path: poolDirectory)
        let registry = try AgentLeasePaths.open(selectedRoot: HostCompilationAdmission.selectedRoot(environment: environment))
        let resources = try ResourceSet(exclusive: [], shared: [resource(in: pool)])
        let runID = UUID().uuidString
        let ownership = try await LeaseSet.acquire(
            resources, paths: registry, waitSeconds: waitSeconds, environment: environment
        ) { lease in
            LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: runID,
                         coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                         label: "Use Xcode compilation cache", bead: nil, acquiredAt: RunRecord.timestamp())
        }
        defer { ownership.release() }
        try Task.checkCancellation()
        let store = try prepare(in: pool)
        return try await operation(store, ownership.inheritedDescriptors)
    }

    func resource(in pool: RetainedArtifactDirectory) -> String {
        "xcode-cas:\(pool.fingerprint.device):\(pool.fingerprint.inode):\(name)"
    }

    func prepare(in pool: RetainedArtifactDirectory) throws -> RetainedArtifactDirectory {
        try WarmBuildSlot.childDirectory(name, parent: pool)
    }

    private static func validate(_ path: String) throws {
        // Xcode expands settings, splits prefix pairs at '=' and writes paths into
        // quoted module maps. Require canonical absolute spellings without metacharacters.
        let reserved = CharacterSet(charactersIn: "$=\"\\").union(.controlCharacters)
        guard path.hasPrefix("/"), path.rangeOfCharacter(from: reserved) == nil,
              !path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().contains(where: {
                  $0.isEmpty || $0 == "." || $0 == ".."
              }) else {
            throw BuildSlotError.invalidXcodeCachePath(path)
        }
    }

    private static func mappings(_ path: String, to prefix: String) -> [String] {
        // Xcode can shorten a canonical macOS path while the compiler still sees
        // its /private spelling. Both need the same prefix. Quotes belong to
        // Xcode's StringList syntax, inside one literal build-setting argument.
        var paths = [path]
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            paths.append(String(path.dropFirst("/private".count)))
        }
        return paths.map { "\"\($0)=\(prefix)\"" }
    }
}
