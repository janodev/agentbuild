import AgentLeaseCore
import Darwin
import Foundation

public enum HostAdmissionError: Error, Equatable, Sendable {
    case invalidOverride
    case accountHomeUnavailable(Int32)
    case invalidLabel
    case expiredLease
    case nestedAdmission
}

public typealias CompilationAdmissionError = HostAdmissionError

enum HostAdmissionCore {
    @TaskLocal
    private static var activeRegistries: Set<String> = []

    static func selectedRoot(environment: [String: String]) throws -> String {
        if let selected = environment[HostCompilationAdmission.homeEnvironmentKey] {
            guard selected.hasPrefix("/"), !selected.utf8.contains(0) else {
                throw HostAdmissionError.invalidOverride
            }
            return selected
        }
        return try defaultAccountRegistry()
    }

    static func withLease<Result: Sendable>(
        kind: String,
        environment: [String: String],
        label: String,
        waitSeconds: Double?,
        onContention: @Sendable (ResourceLease, BoundedMetadataRead) -> Void,
        operation: @Sendable (LeaseSet, AgentLeasePaths, String) async throws -> Result
    ) async throws -> Result {
        guard (1...256).contains(label.utf8.count), !label.utf8.contains(0) else {
            throw HostAdmissionError.invalidLabel
        }
        let selectedRoot = try selectedRoot(environment: environment)
        let canonicalRoot = canonicalPath(selectedRoot)
        let policy = try LeasePolicy(stateRoot: canonicalRoot)
        let resources = try policy.resources(for: kind)
        try rejectNestedHostAdmission(targetCanonicalRoot: canonicalRoot, policy: policy, environment: environment)

        let paths = try AgentLeasePaths.open(selectedRoot: selectedRoot)
        let openedCanonicalRoot = canonicalPath(paths.rootPath)
        if openedCanonicalRoot != canonicalRoot {
            try rejectNestedHostAdmission(targetCanonicalRoot: openedCanonicalRoot, policy: policy, environment: environment)
        }

        let runID = UUID().uuidString
        let acquiredAt = RunRecord.timestamp()
        let coordinatorPID = getpid()
        let ownership = try await LeaseSet.acquire(
            resources, paths: paths, waitSeconds: waitSeconds, environment: environment,
            initialMetadata: { lease in
                LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode,
                             runID: runID, coordinatorPID: coordinatorPID, childPID: nil,
                             mode: .run, state: .acquired, label: label, bead: nil,
                             acquiredAt: acquiredAt)
            },
            onContention: onContention
        )
        defer { ownership.release() }
        try Task.checkCancellation()

        var updatedRegistries = activeRegistries
        updatedRegistries.insert(canonicalRoot)
        updatedRegistries.insert(openedCanonicalRoot)
        return try await $activeRegistries.withValue(updatedRegistries) {
            try await operation(ownership, paths, runID)
        }
    }

    private static func rejectNestedHostAdmission(
        targetCanonicalRoot: String,
        policy: LeasePolicy,
        environment: [String: String]
    ) throws {
        if activeRegistries.contains(targetCanonicalRoot) {
            throw HostAdmissionError.nestedAdmission
        }
        guard let held = environment[ChildEnvironment.heldResourcesKey], !held.isEmpty else {
            return
        }
        let heldSet = Set(held.split(separator: ",").map(String.init))
        // A wrapper started before the policy changed can still hold the standard resources.
        let hostResources = policy.resources.union(LeasePolicy.standard.resources)
        guard !heldSet.isDisjoint(with: hostResources) else {
            return
        }
        let inheritedRegistryRoot: String?
        if let explicitHome = environment[AgentLeasePaths.homeEnvironmentKey], !explicitHome.isEmpty {
            inheritedRegistryRoot = explicitHome
        } else {
            inheritedRegistryRoot = try? defaultAccountRegistry()
        }
        if let inheritedRegistryRoot, canonicalPath(inheritedRegistryRoot) == targetCanonicalRoot {
            throw HostAdmissionError.nestedAdmission
        }
    }

    private static func defaultAccountRegistry() throws -> String {
        // getpwuid_r uses the effective account, never the mutable HOME variable.
        let size = sysconf(_SC_GETPW_R_SIZE_MAX)
        var buffer = [CChar](repeating: 0, count: max(size > 0 ? Int(size) : 16_384, 1_024))
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let code = getpwuid_r(geteuid(), &entry, &buffer, buffer.count, &result)
        guard code == 0, let result, let home = result.pointee.pw_dir else {
            throw HostAdmissionError.accountHomeUnavailable(code == 0 ? ENOENT : code)
        }
        let accountHome = String(cString: home)
        guard accountHome.hasPrefix("/") else {
            throw HostAdmissionError.accountHomeUnavailable(EINVAL)
        }
        return accountHome + "/.agentlease"
    }

    private static func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let standardized = URL(fileURLWithPath: path).standardized
        var current = standardized
        var trailing: [String] = []
        while current.path != "/" {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var base = URL(fileURLWithPath: String(cString: resolved))
                for component in trailing.reversed() {
                    base.appendPathComponent(component)
                }
                return base.path
            }
            trailing.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        return standardized.path
    }
}
