internal import Algorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import Processes
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

enum PendingSpaceMembership: Sendable {
    struct Window: Sendable {
        let record: WindowRecord
        let process: ProcessInstance
        let observed: [SpaceRecord.ID]

        var current: Set<SpaceRecord.ID> { Set(observed) }

        var owner: WindowOwner { WindowOwner(record, process: process) }

        func observing(_ spaces: [SpaceRecord.ID]?, expecting goal: Set<SpaceRecord.ID>) -> Self? {
            spaces.flatMap { spaces in Set(spaces) == goal ? Self(record: record, process: process, observed: spaces) : nil }
        }

        func removing(_ spaces: Set<SpaceRecord.ID>, retaining required: SpaceRecord.ID? = nil) throws(WindowServerError) -> Set<SpaceRecord.ID> {
            let remaining = current.subtracting(spaces)
            let isKept = required.map(remaining.contains) != false && !spaces.contains(0)
            try WindowServerError.require(isKept && (remaining == current || (!remaining.isEmpty && record.isSticky == false)), .refused)
            return remaining
        }
    }

    case reserved(UUID)
    case submitted(UUID, Window, Set<SpaceRecord.ID>)

    var reservation: UUID? {
        switch self {
        case .reserved(let request): request
        case .submitted: nil
        }
    }

    func isSettled(by window: Window) -> Bool {
        switch self {
        case .reserved: false
        case .submitted(_, let held, let goal): goal == window.current || !held.owner.agrees(with: window.owner)
        }
    }

    func kept(by successor: WindowOwner) -> Self? {
        switch self {
        case .submitted(_, let held, _) where !held.owner.agrees(with: successor): nil
        case .reserved, .submitted: self
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    @discardableResult public func move(
        _ windows: [WindowRecord], toManagedSpace destination: SpaceRecord.ID, from source: SpaceRecord.ID? = nil, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try await changeSpaceMembership(
            of: windows, by: .moving, including: destination, settlingWithin: timeout, clock: clock,
            expecting: { member, spaces throws(WindowServerError) in
                let opening = member.observed.count == 1 ? spaces[member.observed[0]] : nil
                let isMovable = opening.map { space in (space.isManaged || space.kind == .unmanaged) && (source ?? space.id) == space.id } == true && member.record.isSticky == false
                try WindowServerError.require(spaces[destination]?.isManaged == true && (member.observed == [destination] || isMovable), .refused)
                return [destination]
            })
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
            of: windows, by: .adding, including: destination, leaving: removals, settlingWithin: timeout, clock: clock,
            expecting: { member, spaces throws(WindowServerError) in
                let keepsAll = member.current == [destination] || removals?.isDisjoint(with: member.current) == true
                let isUnmanaged = spaces[destination]?.kind == .unmanaged && sources?.contains(0) != true
                try WindowServerError.require(isUnmanaged && (removals != nil || member.current.count == 1) && (keepsAll || member.record.isSticky == false), .refused)
                return member.current.union([destination])
            })
    }

    @discardableResult public func remove(
        _ windows: [WindowRecord], fromSpaces spaces: Set<SpaceRecord.ID>, retaining required: SpaceRecord.ID? = nil, settlingWithin timeout: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try await changeSpaceMembership(
            of: windows, by: .removing, settlingWithin: timeout, clock: clock, expecting: { member, _ throws(WindowServerError) in try member.removing(spaces, retaining: required) })
    }

    public func resolveSpaceMembership(of window: WindowRecord, accepting observed: Set<SpaceRecord.ID>) throws(WindowServerError) {
        let pending = spaceMembershipChanges.withLock { $0[window.id] }
        let current = try currentWindow(matching: window)
        switch pending {
        case nil: return
        case .reserved?: throw .unansweredMayHaveRun
        case .submitted(let request, let held, _)?:
            let owner = try WindowOwner(current, process: transport.processInstance(current.ownerPID))
            let membership = try WindowServerError.require(spaceMembership(of: current.id), or: .unanswered)
            try WindowServerError.require(held.owner.agrees(with: owner) && !observed.isEmpty && observed == Set(membership), .unansweredMayHaveRun)
            try spaceMembershipChanges.withLock { pending throws(WindowServerError) in
                switch pending[window.id] {
                case .submitted(request, _, _)?: pending[window.id] = nil
                case .reserved?, .submitted?: throw .unansweredMayHaveRun
                case nil: return
                }
            }
        }
    }

    // --- [MEMBERSHIP_PHASES]

    private func changeSpaceMembership(
        of windows: [WindowRecord], by change: skylight_space_membership, including destination: SpaceRecord.ID? = nil, leaving sources: Set<SpaceRecord.ID>? = [],
        settlingWithin timeout: Duration, clock: some Clock<Duration>,
        expecting target: (PendingSpaceMembership.Window, [SpaceRecord.ID: SpaceRecord]) throws(WindowServerError) -> Set<SpaceRecord.ID>
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try WindowServerError.checkCancellation()
        let request = UUID()
        let ids = Array(windows.map(\.id).uniqued())
        let requested = Dictionary(grouping: windows, by: \.id)
        let prior = try spaceMembershipChanges.withLock { pending throws(WindowServerError) -> [CGWindowID: PendingSpaceMembership] in
            let submitted = pending.filter { requested[$0.key] != nil }
            try WindowServerError.require(submitted.values.allSatisfy { $0.reservation == nil }, .unansweredMayHaveRun)
            pending.merge(requested.mapValues { _ in .reserved(request) }) { _, next in next }
            return submitted
        }
        let unresolved = Mutex(prior)
        defer {
            let remaining = unresolved.withLock(\.self)
            spaceMembershipChanges.withLock { pending in ids.filter { pending[$0]?.reservation == request }.forEach { id in pending[id] = remaining[id] } }
        }
        let records = try self.windows(.ids(ids), reading: [])
        let owners = records.ownerProcesses(using: transport)
        let members = try ids.map { id throws(WindowServerError) -> PendingSpaceMembership.Window in
            let record = try WindowServerError.require(records[id: id], or: .absent)
            let isOwned = record.ownerPID > 0 && record.ownerConnection != 0 && requested[id]?.allSatisfy { $0.sameOwner(as: record) } == true
            try WindowServerError.require(isOwned, .absent)
            let process = try WindowServerError.require(owners[record.ownerPID], or: .unanswered).get()
            let member = try PendingSpaceMembership.Window(record: record, process: process, observed: WindowServerError.require(spaceMembership(of: id), or: .unanswered))
            try WindowServerError.require(prior[id]?.isSettled(by: member) != false, .unansweredMayHaveRun)
            unresolved.withLock { $0[id] = nil }
            return member
        }
        let (opening, destinations) = (Set(members.flatMap(\.observed)), Set([destination].compactMap(\.self)))
        let spaces = try withQueryConnection { query throws(WindowServerError) in try transport.spacesForChange(opening.union(destinations), on: query) }
        let deadline = clock.now.advanced(by: max(timeout, .zero))
        func apply(
            _ change: skylight_space_membership, to members: [PendingSpaceMembership.Window],
            expecting goal: (PendingSpaceMembership.Window) throws(WindowServerError) -> Set<SpaceRecord.ID>
        ) async throws(WindowServerError) -> [PendingSpaceMembership.Window] {
            let choices = try members.map { member throws(WindowServerError) in try (member: member, goal: goal(member)) }
            let moving = choices.filter { $0.member.current != $0.goal }
            let ids = moving.map(\.member.record.id)
            let (held, failure) = try verified(moving.map(\.member))
            try failure?.raise()
            try WindowServerError.require(held.count == moving.count, .absent)
            try requireOpen()
            try WindowServerError.require(spaceMembershipChanges.withLock { pending in ids.allSatisfy { pending[$0]?.reservation == request } }, .absent)
            let changed = moving.flatMap { member, goal -> Set<SpaceRecord.ID> in change == .removing ? member.current.subtracting(goal) : goal.subtracting(member.current) }
            let status: CGError = moving.isEmpty ? .success : transport.changeMembership(sharedConnectionID, ids, Set(changed).sorted(), change)
            try WindowServerError.checkSubmission(status, awaitingObservation: true)
            unresolved.withLock { $0 = Dictionary(uniqueKeysWithValues: moving.map { ($0.member.record.id, .submitted(request, $0.member, $0.goal)) }) }
            do throws(WindowServerError) {
                return try await moving.isEmpty
                    ? members
                    : clock.settled(until: deadline) { [self] () throws(WindowServerError) -> [PendingSpaceMembership.Window]? in
                        let (windows, failure) = try verified(choices.compactMap { member, goal in member.observing(spaceMembership(of: member.record.id), expecting: goal) })
                        let confirmed = spaceMembershipChanges.withLock { pending in windows.filter { pending[$0.record.id]?.reservation == request } }
                        unresolved.withLock { pending in confirmed.forEach { pending[$0.record.id] = nil } }
                        try failure?.raise()
                        return confirmed.count == choices.count ? confirmed : nil
                    }
            } catch { throw error.afterSubmission }
        }
        let observed = try await apply(change, to: members) { member throws(WindowServerError) in try target(member, spaces) }
        let removals = (sources ?? opening).intersection(opening).subtracting(destinations)
        do throws(WindowServerError) {
            let settled = try await removals.isEmpty
                ? observed : apply(.removing, to: observed) { member throws(WindowServerError) in try member.removing(removals, retaining: destination) }
            return Dictionary(uniqueKeysWithValues: settled.map { ($0.record.id, $0.observed) })
        } catch { throw members.map(\.current) == observed.map(\.current) ? error : error.afterSubmission }
    }

    private func verified(
        _ members: [PendingSpaceMembership.Window]
    ) throws(WindowServerError) -> (windows: [PendingSpaceMembership.Window], failure: WindowServerError?) {
        let current = try windows(.ids(members.map(\.record.id)), reading: [])
        let owners = current.ownerProcesses(using: transport)
        let held = members.compactMap { member in
            current[id: member.record.id].flatMap { record in
                owners[record.ownerPID]?[case: \.success] == member.process && member.record.sameOwner(as: record)
                    ? PendingSpaceMembership.Window(record: record, process: member.process, observed: member.observed) : nil
            }
        }
        return (held, owners.values.firstNonNil { $0[case: \.failure] })
    }
}
