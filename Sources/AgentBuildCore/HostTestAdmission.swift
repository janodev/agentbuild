import AgentLeaseCore
import Foundation

/// Account-wide coordination mode for test execution in the host registry.
public enum HostTestMode: String, Codable, Equatable, Sendable {
    /// Acquires shared `host:test`, allowing concurrent standard tests and
    /// compilation while excluding (and being excluded by) an acquired
    /// exclusive performance-test lease.
    case standard
    /// Acquires exclusive `host:compile` and exclusive `host:test`, draining
    /// active builds and tests and blocking new participating workloads until
    /// measurement finishes.
    case performance
}

/// Account-wide test and performance-test admission sharing the same registry
/// as `HostCompilationAdmission`.
public struct HostTestAdmission: Sendable {
    public static let homeEnvironmentKey = HostCompilationAdmission.homeEnvironmentKey
    public static let resource = "host:test"
    public static let compilationResource = HostCompilationAdmission.resource

    public init() {}

    public static func selectedRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        try HostAdmissionCore.selectedRoot(environment: environment)
    }

    public static func resourceSet(for mode: HostTestMode) throws -> ResourceSet {
        switch mode {
        case .standard:
            try ResourceSet(exclusive: [], shared: [Self.resource])
        case .performance:
            try ResourceSet(exclusive: [Self.compilationResource, Self.resource], shared: [])
        }
    }

    public static func defaultLabel(for mode: HostTestMode) -> String {
        switch mode {
        case .standard: "agentbuild test execution"
        case .performance: "agentbuild performance test"
        }
    }

    /// The caller must acquire its graph/cache/slot ownership before entering
    /// this scope, and must not hold an active host compilation or test lease
    /// on the same registry. Never acquire `host:compile` inside a `.standard`
    /// test lease. Await complete child retirement inside `operation`.
    public func withLease<Result: Sendable>(
        mode: HostTestMode = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        label: String? = nil,
        waitSeconds: Double? = nil,
        onContention: @Sendable (ResourceLease, BoundedMetadataRead) -> Void = { _, _ in },
        operation: @Sendable (HostTestLease) async throws -> Result
    ) async throws -> Result {
        let resolvedLabel = label ?? Self.defaultLabel(for: mode)
        let resources = try Self.resourceSet(for: mode)
        return try await HostAdmissionCore.withLease(
            resources: resources,
            environment: environment,
            label: resolvedLabel,
            waitSeconds: waitSeconds,
            onContention: onContention
        ) { ownership, paths, runID in
            try await operation(HostTestLease(
                mode: mode,
                expectedDescriptorCount: resources.leases.count,
                ownership: ownership,
                paths: paths,
                runID: runID
            ))
        }
    }
}

/// A borrowed capability valid only inside `HostTestAdmission.withLease`.
/// No unlock API escapes; scope exit closes references, never `LOCK_UN`.
public final class HostTestLease: Sendable {
    private let expectedDescriptorCount: Int
    private let ownership: LeaseSet
    private let paths: AgentLeasePaths
    public let mode: HostTestMode
    public let runID: String

    fileprivate init(
        mode: HostTestMode,
        expectedDescriptorCount: Int,
        ownership: LeaseSet,
        paths: AgentLeasePaths,
        runID: String
    ) {
        self.mode = mode
        self.expectedDescriptorCount = expectedDescriptorCount
        self.ownership = ownership
        self.paths = paths
        self.runID = runID
    }

    public var registryRoot: String { paths.rootPath }
    public var metadataWriteIssues: [MetadataWriteIssue] { ownership.metadataWriteIssues }
    public var leases: [ResourceLease] { ownership.leases }

    public func inheritedDescriptors() throws -> [Int32] {
        let descriptors = ownership.inheritedDescriptors
        guard descriptors.count == expectedDescriptorCount else {
            throw HostAdmissionError.expiredLease
        }
        return descriptors
    }

    public func inheritedLeaseDescriptors() throws -> [InheritedLeaseDescriptor] {
        let descriptors = ownership.inheritedLeaseDescriptors
        guard descriptors.count == expectedDescriptorCount else {
            throw HostAdmissionError.expiredLease
        }
        return descriptors
    }
}
