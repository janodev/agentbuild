import AgentBuildCore
import AgentLeaseCore
import ArgumentParser
import Foundation

struct PerformanceTestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "performance-test",
        abstract: "Run a performance-test command exclusively against host compilation and test leases.",
        discussion: """
        Acquires what the lease policy assigns to performance-test, by default exclusive
        host:compile and exclusive host:test, in the account-wide
        host registry (AGENTLEASE_COMPILE_HOME or the effective account's ~/.agentlease),
        then runs the command after -- while retaining raw stdout/stderr logs and native
        termination evidence. Compile the benchmark binary before invoking this route so
        exclusive host locks are held only during measurement.
        """
    )

    @Option(help: "Absolute AgentLease host registry override; defaults to AGENTLEASE_COMPILE_HOME or ~/.agentlease.")
    var leaseHome: String?

    @Option(help: "Absolute child working directory; defaults to the current directory.")
    var workingDirectory: String?

    @Option(help: "Absolute evidence directory; defaults to Artifacts/AgentBuild in the working directory.")
    var artifactsRoot: String?

    @Option(help: "Human-readable lease label.")
    var label = HostTestAdmission.defaultLabel(for: .performance)

    @Option(help: "Maximum seconds to wait for host:compile and host:test admission.")
    var waitSeconds: Double?

    @Option(help: "Queue priority (normal or high). Overrides AGENTLEASE_PRIORITY and the policy.")
    var priority: String?

    @Flag(help: "Print only the final JSON report to standard output.")
    var json = false

    @Argument(parsing: .captureForPassthrough, help: "Absolute executable followed by its literal arguments.")
    var command: [String] = []

    mutating func run() async throws {
        // captureForPassthrough retains the option terminator. Remove only its
        // leading occurrence; later -- values belong to the child unchanged.
        let invocation = command.first == "--" ? Array(command.dropFirst()) : command
        guard let executable = invocation.first else {
            throw ValidationError("Provide an absolute executable after --.")
        }
        let directory = workingDirectory ?? FileManager.default.currentDirectoryPath
        let resolvedLeaseHome: String
        do {
            if let leaseHome {
                resolvedLeaseHome = leaseHome
            } else {
                resolvedLeaseHome = try HostTestAdmission.selectedRoot(environment: ProcessInfo.processInfo.environment)
            }
        } catch {
            throw ValidationError(String(describing: error))
        }
        let request: ManagedCommand
        do {
            let resources = try HostTestAdmission.resourceSet(
                for: .performance, policy: LeasePolicy(stateRoot: resolvedLeaseHome)
            )
            let leases = resources.leases
            request = try ManagedCommand(
                executable: executable,
                arguments: Array(invocation.dropFirst()),
                workingDirectory: directory,
                artifactsRoot: artifactsRoot ?? URL(fileURLWithPath: directory)
                    .appendingPathComponent("Artifacts/AgentBuild").path,
                exclusiveResources: leases.filter { $0.mode == .exclusive }.map(\.resource.value),
                sharedResources: leases.filter { $0.mode == .shared }.map(\.resource.value),
                leaseHome: resolvedLeaseHome,
                label: label,
                waitSeconds: waitSeconds,
                priority: LeasePriority.resolve(option: priority, fallback: resources.priority)
            )
        } catch {
            throw ValidationError(String(describing: error))
        }
        try await ManagedCommandCLIExecutor.run(request, json: json)
    }
}
