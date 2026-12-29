internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import Processes
internal import Synchronization
internal import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

enum PendingSpaceMembership: Sendable {
    struct Window: Sendable {
        let record: WindowRecord
        let process: ProcessInstance?
        let observed: [SpaceRecord.ID]

        var current: Set<SpaceRecord.ID> { Set(observed) }

        func wasReplaced(by other: Window) -> Bool {
            record.ownerPID != other.record.ownerPID || (record.ownerConnection != 0 && other.record.ownerConnection != 0 && record.ownerConnection != other.record.ownerConnection)
                || process?.hasExited == true || (process != nil && other.process != nil && process != other.process)
        }

        func removing(_ spaces: Set<SpaceRecord.ID>, retaining required: SpaceRecord.ID? = nil) throws(WindowServerError) -> Set<SpaceRecord.ID> {
            let before = current
            return switch before.subtracting(spaces) {
            case let remaining where required.map(remaining.contains) == false || spaces.contains(0): throw .refused
            case before: before
            case let remaining where !remaining.isEmpty && record.isSticky == false: remaining
            default: throw .refused
            }
        }
    }

    case reserved(UUID)
    case submitted(UUID, Window, Set<SpaceRecord.ID>)

    var reservation: UUID? {
        switch self {
        case .reserved(let token): token
        case .submitted: nil
        }
    }
}

enum SpaceChange {
    static func checkSubmission(_ status: CGError, awaitingObservation: Bool = false) throws(WindowServerError) {
        switch status {
        case .cannotComplete where !awaitingObservation: throw .unansweredMayHaveRun
        case .success, .cannotComplete: ()
        default: throw .init(status)
        }
    }

    static func settled<Value: Sendable>(within timeout: Duration, clock: some Clock<Duration>, by observation: @escaping @Sendable () -> Value?) async throws(WindowServerError) -> Value {
        let deadline = clock.now.advanced(by: max(.zero, timeout))
        switch observation() {
        case let result?: return result
        case nil where clock.now >= deadline || Task.isCancelled: throw .unansweredMayHaveRun
        case nil:
            let remaining = clock.now.duration(to: deadline)
            let interval = max(clock.minimumResolution, min(.milliseconds(16), remaining))
            let result = await Task.withDeadline(in: remaining, clock: clock) { await AsyncTimerSequence(interval: interval, clock: clock).compactMap { _ in observation() }.first { _ in true } }
            return switch result.flatMap(\.self) ?? observation() {
            case let observed?: observed
            case nil: throw .unansweredMayHaveRun
            }
        }
    }

    static func wait(within timeout: Duration = .milliseconds(250), until observed: () -> Bool) throws(WindowServerError) {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let observations = sequence(first: ContinuousClock.now) { _ in
            let remaining = ContinuousClock.now.duration(to: deadline)
            switch (remaining > .zero, Task.isCancelled) {
            case (true, false):
                Thread.sleep(forTimeInterval: min(.milliseconds(16), remaining) / .seconds(1))
                return ContinuousClock.now
            default: return nil
            }
        }
        switch observations.contains(where: { _ in observed() }) {
        case true: ()
        case false: throw .unansweredMayHaveRun
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    @discardableResult public func move(
        _ windows: [WindowRecord], toManagedSpace destination: SpaceRecord.ID, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try await changeSpaceMembership(
            of: windows, including: destination, settlingWithin: timeout, clock: clock,
            expecting: { member, spaces throws(WindowServerError) in
                switch (spaces[destination]?.isManaged, member.observed.count, member.observed.first, member.record.isSticky) {
                case (true?, 1, destination?, _): [destination]
                case (true?, 1, let source?, false?) where spaces[source]?.isManaged == true || spaces[source]?.kind == .unmanaged: [destination]
                default: throw .refused
                }
            }, submit: { ids, backend in self.transport.moveToManagedSpace(self.sharedConnectionID, ids, destination, backend == .preferred) })
    }

    @discardableResult public func add(
        _ windows: [WindowRecord], toUnmanagedSpace destination: SpaceRecord.ID, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] { try await move(windows, fromSpaces: [], toUnmanagedSpace: destination, settlingWithin: timeout, clock: clock) }

    @discardableResult public func move(
        _ windows: [WindowRecord], fromSpaces sources: Set<SpaceRecord.ID>? = nil, toUnmanagedSpace destination: SpaceRecord.ID, settlingWithin timeout: Duration,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        let removals = sources?.subtracting([destination])
        return try await changeSpaceMembership(
            of: windows, including: destination, settlingWithin: timeout, clock: clock, thenRemoving: { members in removals ?? Set(members.flatMap(\.observed)).subtracting([destination]) },
            expecting: { member, spaces throws(WindowServerError) in
                switch member.current {
                case _ where spaces[destination]?.kind != .unmanaged || sources?.contains(0) == true: throw .refused
                case let current where removals == nil && current.count != 1: throw .refused
                case let current where current == [destination] || removals?.isDisjoint(with: current) == true || member.record.isSticky == false: current.union([destination])
                default: throw .refused
                }
            }, submit: { ids, backend in addSkyLightWindows(connection: self.sharedConnectionID, to: destination.rawValue, windows: ids.span, membership: .adding, backend: backend) })
    }

    public func resolveSpaceMembership(of window: WindowRecord, accepting observed: Set<SpaceRecord.ID>) throws(WindowServerError) {
        let prior = spaceMembershipChanges.withLock { $0[window.id] }
        let current = try currentWindow(matching: window)
        let membership = spaceMembership(of: current.id)
        try spaceMembershipChanges.withLock { pending throws(WindowServerError) in
            switch (prior, pending[window.id], membership) {
            case (.submitted(let token, _, _)?, .submitted(let active, let latest, _)?, let spaces?)
            where token == active && latest.process?.hasExited != true && latest.record.sameOwner(as: current) && latest.record.ownerConnection == current.ownerConnection && !observed.isEmpty
                && !observed.contains(0) && observed == Set(spaces):
                pending[window.id] = nil
            case (_, nil, _): ()
            case (_, _, nil): throw .unanswered
            default: throw .unansweredMayHaveRun
            }
        }
    }

    @discardableResult public func remove(
        _ windows: [WindowRecord], fromSpaces spaces: Set<SpaceRecord.ID>, retaining required: SpaceRecord.ID? = nil, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try await changeSpaceMembership(of: windows, settlingWithin: timeout, clock: clock, expecting: { member, _ throws(WindowServerError) in try member.removing(spaces, retaining: required) })
    }

    private func changeSpaceMembership(
        of windows: [WindowRecord], including destination: SpaceRecord.ID? = nil, settlingWithin timeout: Duration, clock: some Clock<Duration>,
        thenRemoving sources: ([PendingSpaceMembership.Window]) -> Set<SpaceRecord.ID> = { _ in [] },
        expecting target: (PendingSpaceMembership.Window, [SpaceRecord.ID: SpaceRecord]) throws(WindowServerError) -> Set<SpaceRecord.ID>,
        submit: (([CGWindowID], skylight_space_backend) -> CGError)? = nil
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try WindowServerError.checkCancellation()
        let request = UUID()
        let ids = Array(windows.map(\.id).uniqued())
        let requested = Dictionary(grouping: windows, by: \.id)
        let prior = try spaceMembershipChanges.withLock { pending throws(WindowServerError) in
            let previous = pending.filter { requested[$0.key] != nil }
            switch previous.values.firstNonNil(\.reservation) {
            case .some: throw .unansweredMayHaveRun
            case nil:
                pending.merge(requested.mapValues { _ in .reserved(request) }) { _, next in next }
                return previous
            }
        }
        let unresolved = Mutex(prior)
        defer {
            let remaining = unresolved.withLock { $0 }
            spaceMembershipChanges.withLock { pending in ids.filter { pending[$0]?.reservation == request }.forEach { id in pending[id] = remaining[id] } }
        }
        let records = try self.windows(.ids(ids), reading: [])
        let owners = records.ownerProcesses
        let members = try ids.map { id throws(WindowServerError) -> PendingSpaceMembership.Window in
            switch records[id: id] {
            case let record? where record.ownerPID > 0 && requested[id]?.allSatisfy({ $0.sameOwner(as: record) }) == true:
                switch spaceMembership(of: id) {
                case let observed? where !observed.contains(0):
                    let member = PendingSpaceMembership.Window(record: record, process: owners[record.ownerPID], observed: observed)
                    switch prior[id] {
                    case .submitted(_, let old, let goal)? where !old.wasReplaced(by: member) && (!old.record.sameOwner(as: record) || goal != member.current): throw .unansweredMayHaveRun
                    default: return member
                    }
                default: throw .unanswered
                }
            default: throw .absent
            }
        }
        unresolved.withLock { $0 = [:] }
        let spaceIDs = Set(members.flatMap(\.observed)).union(destination.map { [$0] } ?? [])
        let spaces = try withQueryConnection { query throws(WindowServerError) in try transport.spacesForChange(spaceIDs, on: query) }
        let deadline = clock.now.advanced(by: max(timeout, .zero))
        func apply(
            _ windows: [PendingSpaceMembership.Window], expecting goal: (PendingSpaceMembership.Window) throws(WindowServerError) -> Set<SpaceRecord.ID>,
            submit operation: (([CGWindowID], skylight_space_backend) -> CGError)? = nil
        ) async throws(WindowServerError) -> [PendingSpaceMembership.Window] {
            let choices = try windows.map { member throws(WindowServerError) in try (member: member, goal: goal(member)) }
            let moving = choices.filter { $0.member.current != $0.goal }
            try WindowServerError.checkCancellation()
            switch moving.first {
            case nil: return windows
            case .some: break
            }
            let status = try withQueryConnection { _ throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                let backend: skylight_space_backend =
                    switch moving.first(where: { $0.member.record.ownerPID != getpid() }) {
                    case .some: .fallback
                    case nil: .preferred
                    }
                let ids = moving.map(\.member.record.id)
                let active = spaceMembershipChanges.withLock { pending in ids.allSatisfy { pending[$0]?.reservation == request } }
                switch operation {
                case _ where !active: throw .absent
                case _ where moving.contains(where: { $0.member.process?.hasExited == true }): throw .noSuchProcess
                case let submit?: return submit(ids, backend)
                case nil:
                    let removed = Set(moving.flatMap { $0.member.current.subtracting($0.goal) })
                    return removeSkyLightWindows(connection: sharedConnectionID, windows: ids.span, from: removed.sorted().map(\.rawValue).span, backend: backend)
                }
            }
            try SpaceChange.checkSubmission(status, awaitingObservation: true)
            unresolved.withLock { $0 = Dictionary(uniqueKeysWithValues: moving.map { ($0.member.record.id, .submitted(request, $0.member, $0.goal)) }) }
            return try await SpaceChange.settled(within: clock.now.duration(to: deadline), clock: clock) { [self] in
                let matches = choices.compactMap { choice -> PendingSpaceMembership.Window? in
                    let held = choice.member
                    return switch spaceMembership(of: held.record.id) {
                    case let spaces? where Set(spaces) == choice.goal: .init(record: held.record, process: held.process, observed: spaces)
                    default: nil
                    }
                }
                let current = try? self.windows(.ids(matches.map(\.record.id)), reading: [])
                let confirmed = matches.compactMap { held -> PendingSpaceMembership.Window? in
                    switch current?[id: held.record.id] {
                    case let record? where held.record.sameOwner(as: record) && held.process?.hasExited != true: .init(record: record, process: held.process, observed: held.observed)
                    default: nil
                    }
                }
                let read = spaceMembershipChanges.withLock { active in confirmed.filter { active[$0.record.id]?.reservation == request } }
                unresolved.withLock { pending in read.forEach { pending[$0.record.id] = nil } }
                return switch read.count {
                case choices.count: read
                default: nil
                }
            }
        }
        let observed = try await apply(members, expecting: { member throws(WindowServerError) in try target(member, spaces) }, submit: submit)
        let removals = sources(members).intersection(spaceIDs)
        let settled =
            switch removals {
            case []: observed
            default:
                try await Result { () async throws(WindowServerError) in
                    try await apply(observed, expecting: { member throws(WindowServerError) in try member.removing(removals, retaining: destination) })
                }.mapError { error in
                    let submitted = zip(members, observed).contains { before, after in before.current != after.current }
                    return submitted ? error.afterSubmission : error
                }.get()
            }
        return Dictionary(uniqueKeysWithValues: settled.map { ($0.record.id, $0.observed) })
    }
}
