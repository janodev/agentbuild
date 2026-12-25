import AgentLeaseCore
import Foundation

/// Account-wide compilation admission is independent of the checkout registry.
public struct HostCompilationAdmission: Sendable {
    public static let homeEnvironmentKey = "AGENTLEASE_COMPILE_HOME"
    /// What compilation takes unless the lease policy of the registry says otherwise.
    public static let resource = "host:compile"
    /// The kind of work in the lease policy.
    static let kind = "compile"

    public init() {}

    public static func selectedRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        try HostAdmissionCore.selectedRoot(environment: environment)
    }

    /// The caller must acquire its graph/cache ownership before entering this scope,
    /// and must not hold an active host test or compilation lease on the same registry.
    /// Await the complete compilation child lifecycle inside `operation`.
    public func withLease<Result: Sendable>(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        label: String = "agentbuild compilation",
        waitSeconds: Double? = nil,
        onContention: @Sendable (BoundedMetadataRead) -> Void = { _ in },
        operation: @Sendable (CompilationLease) async throws -> Result
    ) async throws -> Result {
        return try await HostAdmissionCore.withLease(
            kind: Self.kind,
            environment: environment,
            label: label,
            waitSeconds: waitSeconds,
            onContention: { _, metadata in onContention(metadata) }
        ) { ownership, paths, runID in
            try await operation(CompilationLease(ownership: ownership, paths: paths, runID: runID))
        }
    }
}

/// A borrowed capability valid only inside HostCompilationAdmission.withLease.
/// No unlock API escapes; scope exit closes references, never LOCK_UN.
public final class CompilationLease: Sendable {
    private let expectedDescriptorCount: Int
    private let ownership: LeaseSet
    private let paths: AgentLeasePaths
    public let runID: String

    fileprivate init(ownership: LeaseSet, paths: AgentLeasePaths, runID: String) {
        expectedDescriptorCount = ownership.leases.count
        self.ownership = ownership
        self.paths = paths
        self.runID = runID
    }

    public var registryRoot: String { paths.rootPath }
    public var metadataWriteIssues: [MetadataWriteIssue] { ownership.metadataWriteIssues }

    public func inheritedDescriptors() throws -> [Int32] {
        let descriptors = ownership.inheritedDescriptors
        guard descriptors.count == expectedDescriptorCount else { throw HostAdmissionError.expiredLease }
        return descriptors
    }

    public func inheritedLeaseDescriptors() throws -> [InheritedLeaseDescriptor] {
        let descriptors = ownership.inheritedLeaseDescriptors
        guard descriptors.count == expectedDescriptorCount else { throw HostAdmissionError.expiredLease }
        return descriptors
    }
}
