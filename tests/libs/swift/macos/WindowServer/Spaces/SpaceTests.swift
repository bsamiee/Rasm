internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import Processes
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let (left, right) = (UUID(), UUID())
private let window = WindowRecord(id: 77, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 800, height: 600), ownerConnection: 8)

private let codes: [(source: SpaceRecord.TypeCode.Source, code: UInt32, kind: String, requested: UInt32?)] = [
    (.iterator, 0, "desktop", 0), (.iterator, 4, "fullscreen", 1), (.iterator, 1, "unknown", nil), (.dictionary, 1, "unknown", nil), (.direct, 1, "fullscreen", 1), (.direct, 4, "tiled", 4),
    (.dictionary, 4, "fullscreen", 1), (.dictionary, 42, "unknown", nil), (.iterator, 42, "unknown", nil), (.direct, 42, "unknown", 42), (.direct, .max, "unknown", .max)
]

private let switches: [(layout: SpaceLayout, target: NativeSpaceTarget, display: UUID?, outcome: Result<SpaceRecord.ID, WindowServerError>, submitted: [Desktops.Switch])] = [
    (.separate, .next, nil, .failure(.refused), []), (.separate, .next, right, .success(202), [.init(display: right, space: 202)]),
    (.separate, .space(2), right, .success(203), [.init(display: right, space: 203)]), (.separate, .space(3), right, .failure(.refused), []), (.separate, .previous, right, .failure(.refused), []),
    (.separate, .spaceID(102), nil, .success(102), [.init(display: left, space: 102)]), (.separate, .spaceID(201), right, .success(201), []),
    (.shared(primary: left), .next, right, .success(102), [.init(display: nil, space: 102)]), (.shared(primary: nil), .next, right, .failure(.refused), [])
]

private let transfers: [(observed: [SpaceRecord.ID], owner: Int32, outcome: Result<[SpaceRecord.ID], WindowServerError>, isMoved: Bool)] = [
    ([2], 8, .success([3]), true), ([3], 8, .success([3]), false), ([4], 8, .failure(.refused), false), ([2, 4], 8, .failure(.refused), false), ([], 8, .failure(.refused), false),
    ([2], 9, .failure(.absent), false)
]

final class Desktops: Sendable {
    struct State: Sendable {
        var current: [UUID: SpaceRecord.ID] = [left: 101, right: 201]
        var switches: [Switch] = []
        var spaces: [CGWindowID: [SpaceRecord.ID]] = [77: [1], 88: [1]]
        var changes: [Change] = []
        var visible: [[SpaceRecord.ID]] = []
        var lost: CGWindowID?
        var answers: [CGWindowID: [SpaceRecord.ID]?] = [:]
        var started: UInt64 = 7
    }

    struct Switch: Equatable, Sendable {
        let display: UUID?
        let space: SpaceRecord.ID
    }

    struct Change: Equatable, Sendable {
        let membership: skylight_space_membership
        let windows: [CGWindowID]
        let spaces: [SpaceRecord.ID]
        var backend = skylight_space_backend.fallback
    }

    let state = Mutex(State())

    func connection(_ layout: SpaceLayout = .separate) throws -> ServerConnection {
        let desktop = { @Sendable (id: SpaceRecord.ID, code: UInt32) in SpaceRecord(id: id, type: .init(source: .iterator, code: code)) }
        return try ServerConnection(
            transport: ServerTransport(
                processInstance: { [self] pid in ProcessInstance(pid: pid, started: state.withLock(\.started)) },
                windows: { _, selection, _, _ in [window, WindowRecord(id: 88, ownerPID: 50, bounds: window.bounds, ownerConnection: 8)].filter { record in selection.contains(record.id) } },
                managedDisplays: { [self] _ in
                    let current = state.withLock(\.current)
                    return [
                        ManagedDisplayRecord(displayUUID: left, spaces: [desktop(101, 0), desktop(102, 0)], currentSpaceID: current[left]),
                        ManagedDisplayRecord(displayUUID: right, spaces: [desktop(201, 0), desktop(202, 4), desktop(203, 0)], currentSpaceID: current[right])
                    ]
                }, windowSpaces: { [self] _, id, _ in state.withLock { held in held.answers[id] ?? held.spaces[id] } }, spaceIDs: { _, _ in [1, 2, 3, 4, 9] },
                spaceRecord: { _, id, _ in SpaceRecord(id: id, type: .init(source: .direct, code: (id == 9 ? SpaceRecord.Kind.unmanaged : .desktop).rawValue)) },
                changeMembership: { [self] _, windows, spaces, membership, backend in
                    state.withLock { held in
                        held.changes.append(Change(membership: membership, windows: windows, spaces: spaces, backend: backend))
                        windows.forEach { id in
                            held.spaces[id] =
                                switch membership {
                                case .adding: (held.spaces[id] ?? []) + spaces
                                case .replacing, .moving: spaces
                                case .removing: (held.spaces[id] ?? []).filter { space in !spaces.contains(space) }
                                @unknown default: held.spaces[id]
                                }
                        }
                        held.answers = membership == .removing ? held.lost.map { id in [id: nil] } ?? [:] : held.answers
                        return .success
                    }
                }, spaceLayout: { layout },
                setCurrentSpace: { [self] _, display, space in
                    state.withLock { held in
                        held.switches.append(Switch(display: display, space: space))
                        held.current[display ?? left] = space
                        return .success
                    }
                },
                setSpacesVisible: { [self] _, spaces, _ in
                    state.withLock { $0.visible.append(spaces) }
                    return .success
                }))
    }
}

extension WindowSelection {
    fileprivate func contains(_ id: CGWindowID) -> Bool {
        switch self {
        case .ids(let ids): ids.contains(id)
        case .all, .onscreen, .above, .below: true
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SpaceTests {
    private let desktops = Desktops()

    // --- [KINDS]

    @Test(arguments: codes) func aSpaceIsNamedByTheSourceOfItsCodeAndRequestedOnlyByADirectOne(source: SpaceRecord.TypeCode.Source, code: UInt32, kind: String, requested: UInt32?) throws {
        let type = SpaceRecord.TypeCode(source: source, code: code)
        expectNoDifference(try JSONValue(encoding: type), .object(["source": .string(source.rawValue), "code": .integer(Int128(code)), "kind": .string(kind)]))
        let result = Result { () throws(WindowServerError) in try type.kind.directType.rawValue }
        expectNoDifference(result, requested.map { code in .success(code) } ?? .failure(.refused))
    }

    @Test func aMissingTypeAndAnUnknownCodeDoNotAuthorizeARequestedSpaceKind() {
        let record = SpaceRecord(id: 4, type: nil)
        expectNoDifference(record.kind, nil)
        #expect(!record.isManaged)
        #expect(!record.isFullscreen)
        #expect(throws: WindowServerError.refused) { try SpaceRecord.Kind.unknown(1).directType }
    }

    @Test func aDirectTileParticipatesInManagedSpaceSelection() {
        let tile = SpaceRecord(id: 2, type: .init(source: .direct, code: SpaceRecord.Kind.tiled.rawValue))
        #expect(tile.isManaged)
        #expect(!tile.isFullscreen)
    }

    // --- [NAVIGATION]

    @Test(arguments: switches) func aSwitchNeedsOneDisplayAndCountsDesktopsApartFromFullScreen(
        layout: SpaceLayout, target: NativeSpaceTarget, display: UUID?, outcome: Result<SpaceRecord.ID, WindowServerError>, submitted: [Desktops.Switch]
    ) async throws {
        let connection = try desktops.connection(layout)
        let switched = await Result { () async throws(WindowServerError) in try await connection.switchSpace(to: target, settlingWithin: .zero, on: display, clock: HeldClock()).spaceID }
        expectNoDifference(switched, outcome)
        expectNoDifference(desktops.state.withLock(\.switches), submitted)
    }

    // --- [MEMBERSHIP]

    @Test(arguments: transfers) func aWindowMovesOnlyFromTheSpaceItWasSelectedOn(
        observed: [SpaceRecord.ID], owner: Int32, outcome: Result<[SpaceRecord.ID], WindowServerError>, isMoved: Bool
    ) async throws {
        desktops.state.withLock { $0.spaces[77] = observed }
        let connection = try desktops.connection()
        let selected = WindowRecord(id: 77, ownerPID: 50, bounds: window.bounds, ownerConnection: owner)
        let moved = await Result { () async throws(WindowServerError) in
            try await connection.changeSpaceMembership(of: [selected], by: .managed(3, from: 2), settlingWithin: .seconds(1), clock: HeldClock.stopped)[77] ?? []
        }
        expectNoDifference(moved, outcome)
        expectNoDifference(desktops.state.withLock(\.changes), isMoved ? [.init(membership: .moving, windows: [77], spaces: [3])] : [])
    }

    @Test(arguments: [([9], 7), ([1, 9], 8)] as [([SpaceRecord.ID], UInt64)]) func aMoveNobodyConfirmedHoldsItsWindowUntilItArrivesOrItsProcessIsReplaced(
        observed: [SpaceRecord.ID], started: UInt64
    ) async throws {
        desktops.state.withLock { $0.lost = 88 }
        let connection = try desktops.connection()
        let other = WindowRecord(id: 88, ownerPID: 50, bounds: window.bounds, ownerConnection: 8)
        func add(_ window: WindowRecord) async throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
            try await connection.changeSpaceMembership(of: [window], by: .unmanaged(9, leaving: []), settlingWithin: .zero, clock: HeldClock())
        }
        await #expect(throws: WindowServerError.unansweredMayHaveRun) { try await connection.changeSpaceMembership(of: [window, other], by: .unmanaged(9), settlingWithin: .zero, clock: HeldClock()) }
        let settled = try await add(window)
        expectNoDifference(settled, [77: [9]])
        desktops.state.withLock { $0.answers[88] = [1, 9] }
        await #expect(throws: WindowServerError.unansweredMayHaveRun) { try await add(other) }
        desktops.state.withLock { held in (held.answers[88], held.started) = (observed, started) }
        let arrived = try await add(other)
        expectNoDifference(arrived, [88: observed])
        expectNoDifference(desktops.state.withLock(\.changes), [.init(membership: .adding, windows: [77, 88], spaces: [9]), .init(membership: .removing, windows: [77, 88], spaces: [1])])
    }

    @Test(.timeLimit(.minutes(1))) func aMoveCancelledBeforeItIsSeenStillHoldsItsWindow() async throws {
        desktops.state.withLock { $0.answers[77] = [1] }
        let connection = try desktops.connection()
        let (waits, wait) = AsyncStream<Void>.makeStream()
        let clock = HeldClock { _ in
            wait.yield()
            try await Task.waitForCancellation()
        }
        let moving = Task { try await connection.changeSpaceMembership(of: [window], by: .managed(3), settlingWithin: .seconds(1), clock: clock) }
        _ = await waits.first { _ in true }
        moving.cancel()
        let refusal = await #expect(throws: WindowServerError.self) { try await moving.value }
        expectNoDifference(refusal, .unansweredMayHaveRun)
        await #expect(throws: WindowServerError.unansweredMayHaveRun) { try await connection.changeSpaceMembership(of: [window], by: .managed(3), settlingWithin: .zero, clock: HeldClock()) }
        expectNoDifference(desktops.state.withLock(\.changes), [.init(membership: .moving, windows: [77], spaces: [3])])
    }

    @Test func aVisibilityChangeNamesEachSpaceOnceAndOnlyKnownOnes() throws {
        let connection = try desktops.connection()
        #expect(throws: WindowServerError.absent) { try connection.submitSpaceVisibility(true, spaceIDs: [201, 999]) }
        try connection.submitSpaceVisibility(true, spaceIDs: [201, 201, 202])
        expectNoDifference(desktops.state.withLock(\.visible), [[201, 202]])
    }

    // --- [REMOVAL]

    @Test func aSpaceIsRemovedOnceHoweverLongItTakesToGo() async throws {
        let presence = Mutex<Bool?>(true)
        let removals = Recorded<Void>()
        let space = OwnedSpace.Persisted(
            id: 42, presence: { presence.withLock(\.self) },
            remove: {
                removals.append(())
                presence.withLock { $0 = nil }
                return .success
            })
        await #expect(throws: WindowServerError.unansweredMayHaveRun) { try await space.destroy(settlingWithin: .zero, clock: HeldClock()) }
        presence.withLock { $0 = false }
        try await space.destroy(settlingWithin: .zero, clock: HeldClock())
        expectNoDifference(removals.elements.count, 1)
    }
}
