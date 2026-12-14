import Foundation

enum InstallPlanRegistryError: Error, Sendable {
    case notFound
    case expired
    case alreadyExecuting
    case alreadyConsumed
    case invalidFinalStatus
    case invalidTransition
    case duplicatePlan
    case capacityExceeded
}

// MARK: - Bounded plan registry

// All mutable state is protected by NSLock.
// The registry is process-local: a fixed CLI restart invalidates all plans.
final class InstallPlanRegistry: @unchecked Sendable {
    static let shared = InstallPlanRegistry()

    static let defaultMaximumCount = 128
    static let defaultRetentionInterval: TimeInterval = 30 * 60

    private struct Entry {
        let plan: InstallPlan
        var status: InstallPlanExecutionStatus
        var retainedUntil: Date?
    }

    private let lock = NSLock()
    private let maximumCount: Int
    private let retentionInterval: TimeInterval
    private var plans: [UUID: Entry] = [:]

    // Internal initializer allows isolated, deterministic-capacity tests.
    init(
        maximumCount: Int = InstallPlanRegistry.defaultMaximumCount,
        retentionInterval: TimeInterval = InstallPlanRegistry.defaultRetentionInterval
    ) {
        precondition(maximumCount > 0)
        precondition(retentionInterval >= 0)

        self.maximumCount = maximumCount
        self.retentionInterval = retentionInterval
    }

    // Register a plan. Never evicts a valid pending or executing plan.
    func store(_ plan: InstallPlan) throws {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        guard plans[plan.id] == nil else {
            throw InstallPlanRegistryError.duplicatePlan
        }

        guard plan.expiresAt > now else {
            throw InstallPlanRegistryError.expired
        }

        makeRoomIfNeeded()

        guard plans.count < maximumCount else {
            throw InstallPlanRegistryError.capacityExceeded
        }

        plans[plan.id] = Entry(
            plan: plan,
            status: .pending,
            retainedUntil: nil
        )
    }

    // Atomically claims a plan for exactly one execution request.
    func beginExecution(for id: UUID) throws -> InstallPlan {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        guard var entry = plans[id] else {
            throw InstallPlanRegistryError.notFound
        }

        switch entry.status {
        case .pending:
            guard now < entry.plan.expiresAt else {
                markExpired(&entry, at: now)
                plans[id] = entry
                throw InstallPlanRegistryError.expired
            }

            entry.status = .executing
            plans[id] = entry
            return entry.plan

        case .executing:
            throw InstallPlanRegistryError.alreadyExecuting

        case .expired:
            throw InstallPlanRegistryError.expired

        case .succeeded, .failed, .rolledBack, .recoveryFailed:
            throw InstallPlanRegistryError.alreadyConsumed
        }
    }

    // Only an executing plan may transition to a terminal result.
    func finishExecution(
        for id: UUID,
        with finalStatus: InstallPlanExecutionStatus
    ) throws {
        guard [
            .succeeded,
            .failed,
            .rolledBack,
            .recoveryFailed
        ].contains(finalStatus) else {
            throw InstallPlanRegistryError.invalidFinalStatus
        }

        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        guard var entry = plans[id] else {
            throw InstallPlanRegistryError.notFound
        }

        guard entry.status == .executing else {
            throw InstallPlanRegistryError.invalidTransition
        }

        entry.status = finalStatus
        entry.retainedUntil = now.addingTimeInterval(retentionInterval)
        plans[id] = entry
    }

    // Returns the current status. Expired pending plans enter retention.
    func status(
        for id: UUID
    ) -> InstallPlanExecutionStatus? {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        guard var entry = plans[id] else {
            return nil
        }

        if entry.status == .pending,
           now >= entry.plan.expiresAt {
            markExpired(&entry, at: now)
            plans[id] = entry
        }

        return entry.status
    }

    /// Read-only view of a registered plan for a non-claiming pre-check.
    /// This never changes status and never grants execution rights.
    func plan(for id: UUID) -> InstallPlan? {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        return plans[id]?.plan
    }

    // True only while a plan is pending and has not expired.
    func contains(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        pruneExpiredPlans(at: now)

        guard var entry = plans[id] else {
            return false
        }

        if entry.status == .pending,
           now >= entry.plan.expiresAt {
            markExpired(&entry, at: now)
            plans[id] = entry
        }

        return entry.status == .pending
    }

    private func markExpired(_ entry: inout Entry, at date: Date) {
        guard entry.status == .pending else {
            return
        }

        entry.status = .expired
        entry.retainedUntil = date.addingTimeInterval(retentionInterval)
    }

    // First mark expired pending plans, then remove records whose
    // retention period has elapsed. Executing plans are never removed.
    private func pruneExpiredPlans(at now: Date) {
        let pendingIDs: [UUID] = plans.compactMap { element -> UUID? in
            let (id, entry) = element
            return entry.status == .pending && now >= entry.plan.expiresAt
                ? id
                : nil
        }

        for id in pendingIDs {
            guard var entry = plans[id] else { continue }
            markExpired(&entry, at: now)
            plans[id] = entry
        }

        let removableIDs: [UUID] = plans.compactMap { element -> UUID? in
            let (id, entry) = element
            guard let retainedUntil = entry.retainedUntil,
                  retainedUntil <= now else {
                return nil
            }
            return id
        }

        for id in removableIDs {
            plans.removeValue(forKey: id)
        }
    }

    // If full, evict the oldest expired or terminal records first.
    // Pending-valid and executing records are never eviction candidates.
    private func makeRoomIfNeeded() {
        guard plans.count >= maximumCount else {
            return
        }

        let candidates = plans.compactMap { id, entry
            -> (id: UUID, retainedUntil: Date)? in

            guard let retainedUntil = entry.retainedUntil else {
                return nil
            }

            return (id, retainedUntil)
        }
        .sorted { $0.retainedUntil < $1.retainedUntil }

        for candidate in candidates {
            guard plans.count >= maximumCount else {
                break
            }

            plans.removeValue(forKey: candidate.id)
        }
    }
}
