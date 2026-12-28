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

        func matches(_ other: Window) -> Bool {
            (record.sameOwner(as: other.record) || other.record.sameOwner(as: record)) && process?.hasExited != true && (process == nil || other.process == nil || process == other.process)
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
        let managed = Set(managedDisplays().flatMap { display in display.spaces.filter(\.isManaged).map(\.id) })
        let goal: Set<SpaceRecord.ID> =
            switch destination {
            case 0: throw WindowServerError.refused
            case _ where managed.contains(destination): [destination]
            case _ where try space(id: destination)?.isManaged == true: [destination]
            default: throw WindowServerError.refused
            }
        return try await changeSpaceMembership(
            of: windows, settlingWithin: timeout, clock: clock,
            expecting: { member throws(WindowServerError) in
                switch (member.observed.count, member.observed.first, member.record.isSticky) {
                case (1, let source?, _) where source == destination: goal
                case (1, let source?, false?) where managed.contains(source): goal
                case (1, let source?, false?) where try space(id: source).map({ $0.isManaged || $0.kind == .unmanaged }) == true: goal
                default: throw .refused
                }
            }
        ) { ids, backend in self.transport.moveToManagedSpace(self.sharedConnectionID, ids, destination, backend == .preferred) }
    }

    @discardableResult public func add(
        _ windows: [WindowRecord], toUnmanagedSpace destination: SpaceRecord.ID, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] { try await move(windows, fromSpaces: [], toUnmanagedSpace: destination, settlingWithin: timeout, clock: clock) }

    @discardableResult public func move(
        _ windows: [WindowRecord], fromSpaces sources: Set<SpaceRecord.ID>? = nil, toUnmanagedSpace destination: SpaceRecord.ID, settlingWithin timeout: Duration,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        let removals = sources?.subtracting([destination])
        switch try space(id: destination)?.kind {
        case .unmanaged? where destination != 0 && sources?.contains(0) != true:
            return try await changeSpaceMembership(
                of: windows, settlingWithin: timeout, clock: clock, thenRemoving: { members in removals ?? Set(members.flatMap(\.observed)).subtracting([destination]) },
                expecting: { member throws(WindowServerError) in
                    switch member.current {
                    case let current where removals == nil && current.count != 1: throw .refused
                    case let current where current == [destination] || removals?.isDisjoint(with: current) == true || member.record.isSticky == false: current.union([destination])
                    default: throw .refused
                    }
                }
            ) { ids, backend in addSkyLightWindows(connection: self.sharedConnectionID, to: destination.rawValue, windows: ids.span, membership: .adding, backend: backend) }
        default: throw .refused
        }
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
        try await changeSpaceMembership(
            of: windows, settlingWithin: timeout, clock: clock, expecting: { member throws(WindowServerError) in try member.removing(spaces, retaining: required) },
            submit: { ids, backend in removeSkyLightWindows(connection: self.sharedConnectionID, windows: ids.span, from: spaces.sorted().map(\.rawValue).span, backend: backend) })
    }

    func submitManagedMove(_ window: CGWindowID, to destination: SpaceRecord.ID, ownerPID: pid_t) throws(WindowServerError) -> Bool {
        let target: SpaceRecord? =
            switch managedDisplays().firstNonNil({ $0.spaces[id: destination] }) {
            case let listed? where listed.isManaged: listed
            default: try space(id: destination)
            }
        switch target?.kind {
        case .unmanaged?: return false
        case .desktop?, .fullscreen?: break
        case nil: throw .unanswered
        default: throw .refused
        }
        switch try withQueryConnection({ _ in transport.moveToManagedSpace(sharedConnectionID, [window], destination, ownerPID == getpid()) }) {
        case .notImplemented: return false
        case let status:
            try SpaceChange.checkSubmission(status)
            return true
        }
    }

    private func changeSpaceMembership(
        of windows: [WindowRecord], settlingWithin timeout: Duration, clock: some Clock<Duration>, thenRemoving sources: ([PendingSpaceMembership.Window]) -> Set<SpaceRecord.ID> = { _ in [] },
        expecting target: (PendingSpaceMembership.Window) throws(WindowServerError) -> Set<SpaceRecord.ID>, submit: ([CGWindowID], skylight_space_backend) -> CGError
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
        let members = try ids.map { id throws(WindowServerError) -> PendingSpaceMembership.Window in
            switch (records[id: id], spaceMembership(of: id)) {
            case (nil, _): throw .absent
            case (_, nil): throw .unanswered
            case (_, let observed?) where observed.contains(0): throw .unanswered
            case (let record?, let observed?):
                let matches = requested[id]?.allSatisfy { $0.sameOwner(as: record) }
                let member = PendingSpaceMembership.Window(record: record, process: try? ProcessInstance(of: record.ownerPID), observed: observed)
                switch prior[id] {
                case _ where matches != true || record.ownerPID <= 0: throw .absent
                case .submitted(_, let old, let goal)? where old.matches(member) && goal != member.current: throw .unansweredMayHaveRun
                default: return member
                }
            }
        }
        unresolved.withLock { $0 = [:] }
        let deadline = clock.now.advanced(by: max(timeout, .zero))
        func apply(
            _ windows: [PendingSpaceMembership.Window], expecting goal: (PendingSpaceMembership.Window) throws(WindowServerError) -> Set<SpaceRecord.ID>,
            submit operation: ([CGWindowID], skylight_space_backend) -> CGError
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
                return switch spaceMembershipChanges.withLock({ active in ids.first { active[$0]?.reservation != request } }) {
                case .some: throw .absent
                case nil: operation(ids, backend)
                }
            }
            try SpaceChange.checkSubmission(status, awaitingObservation: true)
            unresolved.withLock { $0 = Dictionary(uniqueKeysWithValues: moving.map { ($0.member.record.id, .submitted(request, $0.member, $0.goal)) }) }
            return try await SpaceChange.settled(within: clock.now.duration(to: deadline), clock: clock) { [self] in
                let read = choices.compactMap { choice -> PendingSpaceMembership.Window? in
                    let held = choice.member
                    switch spaceMembership(of: held.record.id) {
                    case let spaces? where Set(spaces) == choice.goal && held.process?.hasExited != true:
                        return (try? currentWindow(matching: held.record)).map { .init(record: $0, process: held.process, observed: spaces) }
                    default: return nil
                    }
                }
                unresolved.withLock { pending in read.forEach { pending[$0.record.id] = nil } }
                return switch read.count {
                case choices.count: read
                default: nil
                }
            }
        }
        let observed = try await apply(members, expecting: target, submit: submit)
        let removals = sources(members)
        let settled =
            switch removals {
            case []: observed
            default:
                try await apply(observed, expecting: { member throws(WindowServerError) in try member.removing(removals) }) { ids, backend in
                    removeSkyLightWindows(connection: self.sharedConnectionID, windows: ids.span, from: removals.sorted().map(\.rawValue).span, backend: backend)
                }
            }
        return Dictionary(uniqueKeysWithValues: settled.map { ($0.record.id, $0.observed) })
    }
}
