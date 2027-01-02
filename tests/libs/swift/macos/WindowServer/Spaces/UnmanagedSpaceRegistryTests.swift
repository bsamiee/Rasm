internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Fixtures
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

private let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
private let frame = display.insetBy(dx: 100, dy: 100)

private final class Desktop: Sendable {
    struct State: Sendable {
        var frames: [CGWindowID: CGRect] = [77: frame, 88: frame]
        var spaces: [CGWindowID: [SpaceRecord.ID]] = [77: [5], 88: [5]]
        var created: [HiddenWindow.Space] = []
        var destroyed: [SpaceRecord.ID] = []
        var ended: Set<Int32> = []
        var creation = CGError.success
        var change = CGError.success
        var backends: [skylight_space_backend] = []
        var lingers = false
    }

    static let initial = State()
    let state = Mutex(Desktop.initial)

    func client(session: Int32 = 1) -> UnmanagedSpaceClient {
        UnmanagedSpaceClient(
            session: { session }, hasExited: { [self] identity in state.withLock { $0.ended.contains(identity.session) } },
            window: { [self] id in
                let shown = state.withLock { $0.frames[id] }
                return shown.map { frame in .init(identity: .init(session: session, process: ProcessInstance(pid: 23, started: 456), connection: 42), frame: frame) }
            }, membership: { [self] id, _ in state.withLock { $0.spaces[id] } },
            spaceExists: { [self] id, _ in state.withLock { held in held.created.contains { $0.id == id } && (held.lingers || !held.destroyed.contains(id)) } },
            owns: { [self] space in state.withLock { $0.created.contains(space) } },
            create: { [self] _, _ async throws(WindowServerError) in
                try state.withLock { held throws(WindowServerError) in
                    try WindowServerError.check(held.creation)
                    let space = HiddenWindow.Space(id: .init(rawValue: 900 + UInt64(held.created.count)), token: UUID(), bridged: false)
                    held.created.append(space)
                    return space
                }
            },
            destroy: { [self] space throws(WindowServerError) in
                try state.withLock { held throws(WindowServerError) in
                    try WindowServerError.require(!held.spaces.values.contains { $0.contains(space.id) }, .refused)
                    held.destroyed.append(space.id)
                }
            },
            change: { [self] id, space, _, backend throws(WindowServerError) in
                try state.withLock { held throws(WindowServerError) in
                    held.backends.append(backend)
                    try WindowServerError.checkSubmission(held.change)
                    held.spaces[id] = [space]
                }
            }, frame: { [self] id, _ in state.withLock { $0.frames[id] } },
            write: { [self] id, _, frame, _ in
                state.withLock { $0.frames[id] = frame }
                return frame
            }, now: { .testEpoch }, isManaged: { id in id == 5 })
    }

    func registry(_ policy: HidingPolicy = .automatic(), session: Int32 = 1) throws -> UnmanagedSpaceRegistry {
        try UnmanagedSpaceRegistry(client: client(session: session), policy: policy, journalURL: TemporaryFolder.current.url.appending(component: "spaces-journal.json"))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct UnmanagedSpaceRegistryTests {
    private let desktop = Desktop()
    private var journal: URL { get throws { try TemporaryFolder.current.url.appending(component: "spaces-journal.json") } }

    private func afterHiding(_ body: () async throws -> Void) async throws {
        let earlier = try desktop.registry()
        defer { do { try await earlier.shutdown() } catch { Issue.record(error) } }
        _ = try await earlier.hide(windowID: 77, displayBounds: display)
        try await body()
    }

    private func loggingOut(ended: Bool = true, survives: Bool = false, _ body: (UnmanagedSpaceRegistry) async throws -> Void) async throws {
        try await afterHiding {
            desktop.state.withLock { held in
                (held.spaces[77], held.ended) = (Desktop.initial.spaces[77], ended ? [1] : [])
                held.created = survives ? held.created : []
            }
            try await body(desktop.registry(session: 2))
        }
    }

    // --- [HIDING]

    @Test func aSpaceIsRemovedOnceItsLastWindowLeaves() async throws {
        let registry = try desktop.registry()
        let first = try await registry.hide(windowID: 77, displayBounds: display)
        let second = try await registry.hide(windowID: 88, displayBounds: display)
        expectNoDifference(first.placement, second.placement)
        let returned = try await registry.restore(windowID: 77)?.id
        expectNoDifference(returned, 77)
        expectNoDifference(desktop.state.withLock(\.spaces), [77: [5], 88: [900]])
        expectNoDifference(desktop.state.withLock(\.destroyed), [])
        let again = try await registry.hide(windowID: 77, displayBounds: display).placement
        expectNoDifference(again, first.placement)
        try await registry.shutdown()
        expectNoDifference(desktop.state.withLock(\.spaces), Desktop.initial.spaces)
        expectNoDifference(desktop.state.withLock(\.destroyed), [900])
    }

    @Test func eachStepIsWrittenDownBeforeItsEffect() async throws {
        let journal = try self.journal
        let phases = Recorded<[String]>()
        @Sendable func record() throws(WindowServerError) {
            let entries = try WindowServerError.catching { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: journal)) }.array ?? []
            phases.append(entries.flatMap { entry in Array((entry["phase"]?.object ?? [:]).keys) })
        }
        var client = desktop.client()
        let (change, destroy) = (client.change, client.destroy)
        client.change = { id, space, membership, backend throws(WindowServerError) in
            try record()
            try change(id, space, membership, backend)
        }
        client.destroy = { space throws(WindowServerError) in
            try record()
            try destroy(space)
        }
        let registry = try UnmanagedSpaceRegistry(client: client, journalURL: TemporaryFolder.current.url.appending(component: "spaces-journal.json"))
        _ = try await registry.hide(windowID: 77, displayBounds: display)
        try await registry.shutdown()
        expectNoDifference(phases.elements, [["hiding"], ["restoring"], ["cleanupPending"]])
        expectNoDifference(desktop.state.withLock(\.backends), [.fallback, .fallback])
    }

    @Test func aRefusedMoveLeavesTheWindowAndRemovesItsEmptySpace() async throws {
        let registry = try desktop.registry()
        desktop.state.withLock { $0.change = .illegalArgument }
        await #expect(throws: WindowServerError(CGError.illegalArgument)) { try await registry.hide(windowID: 77, displayBounds: display) }
        try await registry.shutdown()
        expectNoDifference(desktop.state.withLock(\.spaces), Desktop.initial.spaces)
        expectNoDifference(desktop.state.withLock(\.destroyed), [900])
    }

    @Test func aWindowNoSpaceCanHoldShowsThePointsAskedForUntilItReturns() async throws {
        let registry = try desktop.registry(.automatic(fallback: .init(exposure: .uniform(2))))
        desktop.state.withLock { $0.creation = .notImplemented }
        let corner = CGRect(x: 1438, y: 898, width: 1240, height: 700)
        let hidden = try await registry.hide(windowID: 77, displayBounds: display).placement
        expectNoDifference(hidden, .offscreen(frame: corner))
        expectNoDifference(desktop.state.withLock(\.frames), [77: corner, 88: frame])
        try await registry.shutdown()
        expectNoDifference(desktop.state.withLock(\.frames), Desktop.initial.frames)
    }

    // --- [RETURN]

    @Test func aWindowThatCannotComeBackStaysHiddenUntilItCan() async throws {
        let registry = try desktop.registry()
        _ = try await registry.hide(windowID: 77, displayBounds: display)
        desktop.state.withLock { $0.change = .illegalArgument }
        await #expect(throws: WindowServerError.recoveryPending([WindowServerError(CGError.illegalArgument)])) { try await registry.recoverPendingJournal() }
        expectNoDifference(desktop.state.withLock(\.destroyed), [])
        desktop.state.withLock { $0.change = .success }
        let recovered = try await registry.recoverPendingJournal().map(\.id)
        expectNoDifference(recovered, [77])
        expectNoDifference(desktop.state.withLock(\.spaces), Desktop.initial.spaces)
        expectNoDifference(desktop.state.withLock(\.destroyed), [900])
    }

    @Test func aSpaceSlowToGoIsNotRemovedTwice() async throws {
        let registry = try desktop.registry()
        _ = try await registry.hide(windowID: 77, displayBounds: display)
        desktop.state.withLock { $0.lingers = true }
        await #expect(throws: WindowServerError.recoveryPending([.unansweredMayHaveRun])) { try await registry.shutdown() }
        desktop.state.withLock { $0.lingers = false }
        try await registry.shutdown()
        expectNoDifference(desktop.state.withLock(\.destroyed), [900])
    }

    // --- [RELAUNCH]

    @Test func aRelaunchBringsBackWhatTheLastRunHid() async throws {
        try await afterHiding {
            let recovered = try await desktop.registry().recoverPendingJournal().map(\.id)
            expectNoDifference(recovered, [77])
            expectNoDifference(desktop.state.withLock(\.spaces), Desktop.initial.spaces)
            expectNoDifference(desktop.state.withLock(\.destroyed), [900])
        }
    }

    @Test func aJournalNobodyCanReadIsReportedOnceAndStopsNoLaterHiding() async throws {
        let registry = try desktop.registry()
        try Data(#"[{"id": 77, "placement": {"space": {"id": 900}}}]"#.utf8).write(to: journal)
        let refusal = await #expect(throws: WindowServerError.self) { try await registry.recoverPendingJournal() }
        expectNoDifference(refusal?.is(\.recoveryPending), true)
        let hidden = try await registry.hide(windowID: 77, displayBounds: display).id
        expectNoDifference(hidden, 77)
        try await registry.shutdown()
    }

    // --- [LOGIN_SESSIONS]

    @Test(arguments: [(false, []), (true, [900])] as [(Bool, [SpaceRecord.ID])]) func aWindowHiddenBeforeALogoutIsForgottenOnceItsProcessHasEnded(
        survives: Bool, destroyed: [SpaceRecord.ID]
    ) async throws {
        try await loggingOut(survives: survives) { registry in
            let recovered = try await registry.recoverPendingJournal()
            expectNoDifference(recovered, [])
            expectNoDifference(desktop.state.withLock(\.destroyed), destroyed)
        }
    }

    @Test func aWindowOfAProcessThatStillRunsInAnotherLoginStaysPending() async throws {
        try await loggingOut(ended: false) { registry in await #expect(throws: WindowServerError.recoveryPending([.refused])) { try await registry.recoverPendingJournal() } }
    }

    @Test func aNumberThatAnEndedProcessLeftHiddenCanBeHiddenAgain() async throws {
        try await loggingOut { registry in
            let hidden = try await registry.hide(windowID: 77, displayBounds: display)
            let owned = try #require(desktop.state.withLock(\.created).first)
            expectNoDifference(hidden.placement, .space(owned, restore: 5))
            try await registry.shutdown()
            expectNoDifference(desktop.state.withLock(\.spaces), Desktop.initial.spaces)
        }
    }
}
