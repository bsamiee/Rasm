internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import OrderedCollections
internal import Processes
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct PendingSpaceMembership: Sendable {
    let request: UUID
    let owner: WindowOwner
    var goal: Set<SpaceRecord.ID>?

    var reservation: UUID? { goal == nil ? request : nil }

    struct Window: Sendable {
        let record: WindowRecord
        let process: ProcessInstance
        let observed: [SpaceRecord.ID]

        var current: Set<SpaceRecord.ID> { Set(observed) }
        var owner: WindowOwner { WindowOwner(record, process: process) }

        func removing(_ spaces: Set<SpaceRecord.ID>, retaining required: SpaceRecord.ID? = nil) throws(WindowServerError) -> Set<SpaceRecord.ID> {
            let current = current
            let remaining = current.subtracting(spaces)
            let isKept = required.map(remaining.contains) != false && !spaces.contains(0)
            try WindowServerError.require(isKept && (remaining == current || (!remaining.isEmpty && record.isSticky == false)), .refused)
            return remaining
        }
    }

    func isSettled(by window: Window) -> Bool { goal == window.current || !owner.agrees(with: window.owner) }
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
                let current = member.current
                let keepsAll = current == [destination] || removals?.isDisjoint(with: current) == true
                let isUnmanaged = spaces[destination]?.kind == .unmanaged && sources?.contains(0) != true
                try WindowServerError.require(isUnmanaged && (removals != nil || current.count == 1) && (keepsAll || member.record.isSticky == false), .refused)
                return current.union([destination])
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
        case nil: ()
        case let held?:
            try WindowServerError.require(held.goal != nil, .unansweredMayHaveRun)
            let owner = try WindowOwner(current, process: transport.processInstance(current.ownerPID))
            let membership = try WindowServerError.require(spaceMembership(of: current.id), or: .unanswered)
            try WindowServerError.require(held.owner.agrees(with: owner) && !observed.isEmpty && !observed.contains(0) && observed == Set(membership), .unansweredMayHaveRun)
            try spaceMembershipChanges.withLock { pending throws(WindowServerError) in
                try WindowServerError.require(pending[window.id].map { $0.request == held.request } != false, .unansweredMayHaveRun)
                pending[window.id] = nil
            }
        }
    }

    private func changeSpaceMembership(
        of windows: [WindowRecord], by change: skylight_space_membership, including destination: SpaceRecord.ID? = nil, leaving sources: Set<SpaceRecord.ID>? = [], settlingWithin timeout: Duration,
        clock: some Clock<Duration>, expecting target: (PendingSpaceMembership.Window, [SpaceRecord.ID: SpaceRecord]) throws(WindowServerError) -> Set<SpaceRecord.ID>
    ) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try WindowServerError.checkCancellation()
        let request = UUID()
        let requested = OrderedDictionary(grouping: windows, by: \.id)
        let ids = Array(requested.keys)
        let prior = try spaceMembershipChanges.withLock { pending throws(WindowServerError) -> [CGWindowID: PendingSpaceMembership] in
            let submitted = pending.filter { requested[$0.key] != nil }
            try WindowServerError.require(submitted.values.allSatisfy { $0.reservation == nil }, .unansweredMayHaveRun)
            pending.merge(requested.compactMap { id, rows in rows.first.map { (id, PendingSpaceMembership(request: request, owner: WindowOwner($0, process: nil))) } }) { _, next in next }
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
            try spaceMembershipChanges.withLock { pending throws(WindowServerError) in
                try WindowServerError.require(pending[id]?.reservation == request, .absent)
                pending[id] = PendingSpaceMembership(request: request, owner: member.owner)
            }
            unresolved.withLock { $0[id] = nil }
            return member
        }
        let opening = Set(members.lazy.flatMap(\.observed))
        let destinations: Set<SpaceRecord.ID> = destination.map { [$0] } ?? []
        let spaces = try withQueryConnection { query throws(WindowServerError) in try transport.spacesForChange(opening.union(destinations), on: query) }
        let deadline = clock.now.advanced(by: max(timeout, .zero))
        func apply(
            _ change: skylight_space_membership, to members: [PendingSpaceMembership.Window], expecting goal: (PendingSpaceMembership.Window) throws(WindowServerError) -> Set<SpaceRecord.ID>
        ) async throws(WindowServerError) -> [PendingSpaceMembership.Window] {
            let choices = try members.map { member throws(WindowServerError) in
                let target = try goal(member)
                let delta = change == .removing ? member.current.subtracting(target) : target.subtracting(member.current)
                return (member: member, goal: target, delta: delta)
            }
            let moving = choices.filter { !$0.delta.isEmpty }
            let ids = moving.map(\.member.record.id)
            let (held, failure) = try verified(moving.map { ($0.member, $0.member.observed) })
            try failure?.raise()
            try WindowServerError.require(held.count == moving.count, .absent)
            try requireOpen()
            try WindowServerError.require(spaceMembershipChanges.withLock { pending in ids.allSatisfy { pending[$0]?.reservation == request } }, .absent)
            let changed = Set(moving.lazy.flatMap(\.delta)).sorted()
            let backend: skylight_space_backend = moving.allSatisfy { $0.member.record.ownerPID == getpid() } ? .preferred : .fallback
            let status: CGError = moving.isEmpty ? .success : transport.changeMembership(sharedConnectionID, ids, changed, change, backend)
            try WindowServerError.checkSubmission(status, awaitingObservation: true)
            unresolved.withLock { $0 = Dictionary(uniqueKeysWithValues: moving.map { ($0.member.record.id, PendingSpaceMembership(request: request, owner: $0.member.owner, goal: $0.goal)) }) }
            do throws(WindowServerError) {
                return try await moving.isEmpty
                    ? members
                    : clock.settled(until: deadline) { [self] () throws(WindowServerError) -> [PendingSpaceMembership.Window]? in
                        let observed = choices.compactMap { choice in spaceMembership(of: choice.member.record.id).flatMap { spaces in Set(spaces) == choice.goal ? (choice.member, spaces) : nil } }
                        let (windows, failure) = try verified(observed)
                        let confirmed = spaceMembershipChanges.withLock { pending in windows.filter { pending[$0.record.id]?.reservation == request } }
                        unresolved.withLock { pending in confirmed.forEach { pending[$0.record.id] = nil } }
                        try failure?.raise()
                        try WindowServerError.require(spaceMembershipChanges.withLock { pending in choices.allSatisfy { pending[$0.member.record.id]?.reservation == request } }, .absent)
                        return confirmed.count == choices.count ? confirmed : nil
                    }
            } catch { throw error.afterSubmission }
        }
        let observed = try await apply(change, to: members) { member throws(WindowServerError) in try target(member, spaces) }
        let removals = (sources ?? opening).intersection(opening).subtracting(destinations)
        do throws(WindowServerError) {
            let settled = try await removals.isEmpty ? observed : apply(.removing, to: observed) { member throws(WindowServerError) in try member.removing(removals, retaining: destination) }
            return Dictionary(uniqueKeysWithValues: settled.map { ($0.record.id, $0.observed) })
        } catch { throw members.elementsEqual(observed, by: { before, after in before.current == after.current }) ? error : error.afterSubmission }
    }

    private func verified(
        _ members: [(member: PendingSpaceMembership.Window, spaces: [SpaceRecord.ID])]
    ) throws(WindowServerError) -> (windows: [PendingSpaceMembership.Window], failure: WindowServerError?) {
        let current = try windows(.ids(members.map(\.member.record.id)), reading: [])
        let owners = current.ownerProcesses(using: transport)
        let held = members.compactMap { member, observed in
            current[id: member.record.id].flatMap { record in
                owners[record.ownerPID]?.success == member.process && member.record.sameOwner(as: record)
                    ? PendingSpaceMembership.Window(record: record, process: member.process, observed: observed) : nil
            }
        }
        return (held, owners.values.firstNonNil(\.failure))
    }
}
