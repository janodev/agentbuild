import AgentLeaseCore
import Dispatch
import Foundation

/// An ordered set of compatible slots. Each slot must have a distinct lease resource.
public struct WarmBuildSlotPool: Sendable {
    private let slots: [WarmBuildSlot]

    /// Throws `BuildSlotError.emptyPool` or `BuildSlotError.duplicateSlot` for invalid input.
    public init(slots: [WarmBuildSlot]) throws {
        guard !slots.isEmpty else { throw BuildSlotError.emptyPool }
        var resources = Set<String>()
        for slot in slots where !resources.insert(slot.resource).inserted {
            throw BuildSlotError.duplicateSlot(slot.resource)
        }
        self.slots = slots
    }

    /// Try each slot without waiting, then queue for one randomly chosen slot.
    /// Another slot may become available sooner. The probes and queue share one
    /// acquisition budget. Zero allows only the probes and nil permits an unbounded wait.
    public func withPreparedSlot<Result: Sendable>(
        worktree: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        waitSeconds: Double? = nil,
        symlinkPolicy: BuildSlotSymlinkPolicy = .withinSource,
        including: @Sendable (String) throws -> Bool,
        operation: @Sendable (PreparedBuildSlot) async throws -> Result
    ) async throws -> Result {
        // Selection ends before either callback starts. Even a timeout naming the
        // acquired slot from the filter or operation must never trigger another try.
        let acquired = try await acquire(worktree: worktree, environment: environment, waitSeconds: waitSeconds)
        return try await acquired.withPreparedSlot(symlinkPolicy: symlinkPolicy, including: including, operation: operation)
    }

    private func acquire(
        worktree: String, environment: [String: String], waitSeconds: Double?
    ) async throws -> WarmBuildSlot.Acquisition {
        let start = DispatchTime.now().uptimeNanoseconds
        if let waitSeconds, !waitSeconds.isFinite || waitSeconds < 0 {
            throw LeaseSetError.invalidWaitSeconds(waitSeconds)
        }

        func remainingWait(for slot: WarmBuildSlot) throws -> Double? {
            try Task.checkCancellation()
            guard let waitSeconds, waitSeconds > 0 else { return waitSeconds }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            guard elapsed < waitSeconds else { throw LeaseSetError.timedOut(slot.resource) }
            return waitSeconds - elapsed
        }

        try Task.checkCancellation()
        for (index, slot) in slots.enumerated() {
            let acquired: WarmBuildSlot.Acquisition?
            do {
                acquired = try await slot.acquire(worktree: worktree, environment: environment) {
                    _ = try remainingWait(for: slot)
                    return 0
                }
            } catch LeaseSetError.timedOut(let resource) where resource == slot.resource {
                acquired = nil
            }
            // A zero-wait probe has no AgentLease deadline of its own.
            _ = try remainingWait(for: slot)
            if let acquired { return acquired }
            if waitSeconds == 0 && index == slots.count - 1 {
                throw LeaseSetError.timedOut(slot.resource)
            }
        }

        let slot = slots[Int.random(in: slots.indices)]
        let acquired = try await slot.acquire(worktree: worktree, environment: environment) {
            try remainingWait(for: slot)
        }
        _ = try remainingWait(for: slot)
        return acquired
    }
}
