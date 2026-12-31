internal import AccessibilityControl
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import SwiftUI
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let start = CGRect(x: 0, y: 0, width: 100, height: 100)
private let target = CGRect(x: 200, y: 40, width: 300, height: 100)
private let request = FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target)
private let adjusted = target.insetBy(dx: 1, dy: 1)
private let held = CGRect(origin: target.origin, size: start.size)

private final class Windows: Sendable {
    struct State: Sendable {
        var frames: [CGWindowID: CGRect] = [:]
        var writes: [(id: CGWindowID, action: WindowAccess.Action)] = []
        var reads: [CGWindowID] = []
        var toggles: [(enabled: Bool, after: Int)] = []
    }

    let state = Mutex(State())

    func writer(
        enhanced: Result<Bool, WindowServerError> = .success(false), assistive: Bool = false, failures: [Bool: WindowServerError] = [:],
        read: @escaping @Sendable (CGRect) throws(WindowServerError) -> CGRect = { frame in frame }, resize: @escaping @Sendable (CGRect, CGSize) -> CGSize = { _, size in size },
        workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessRequests)? = nil, resizable: Bool = true
    ) -> FrameWriter {
        let access = WindowAccess(
            frame: { [self] id, _ throws(WindowServerError) in
                let frame = state.withLock { held in
                    held.reads.append(id)
                    return held.frames[id]
                }
                return try frame.map(read)
            }, isSettable: { _, _, _ in resizable },
            send: { [self] action, id, _ in
                state.withLock { held in
                    held.writes.append((id, action))
                    let frame = held.frames[id] ?? .zero
                    held.frames[id] =
                        switch action {
                        case .position(let origin): CGRect(origin: origin, size: frame.size)
                        case .size(let size): CGRect(origin: frame.origin, size: resize(frame, size))
                        case .raise, .system: held.frames[id]
                        }
                }
            }, enhancedUserInterface: { _ throws(WindowServerError) in try enhanced.get() },
            setEnhancedUserInterface: { [self] enabled, _ throws(WindowServerError) in
                state.withLock { held in held.toggles.append((enabled, held.writes.count)) }
                try failures[enabled]?.raise()
            }, workers: workers)
        return FrameWriter(accessor: access, isAssistiveTechnologyActive: { assistive })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FrameWriterTests {
    struct WriteCase: Sendable {
        var policy = FrameWritePolicy(mode: .positionThenSize)
        var initial: CGRect?
        var enhanced = Result<Bool, WindowServerError>.success(true)
        var assistive = false
        var failures: [Bool: WindowServerError] = [:]
        var read: Result<CGRect, WindowServerError>?
        var written: [WindowAccess.Action] = [.position(target.origin), .size(target.size)]
        var toggles: [Bool] = []
        var outcome = FrameWriteOutcome.applied(target)
    }

    private static let writeCases: [WriteCase] = [
        .init(policy: .init(), initial: CGRect(origin: start.origin, size: target.size), written: [.position(target.origin)], toggles: [false, true]),
        .init(policy: .init(), initial: held, written: [.size(target.size)], toggles: [false, true]),
        .init(policy: .init(mode: .tripleSet), written: [.size(target.size), .position(target.origin), .size(target.size)], toggles: [false, true]), .init(enhanced: .success(false)),
        .init(enhanced: .failure(.absent)), .init(policy: .init(mode: .sizeThenPosition), assistive: true, written: [.size(target.size), .position(target.origin)]),
        .init(policy: .init(mode: .positionThenSize, enhancedUserInterface: .kept)), .init(policy: .init(mode: .positionThenSize, enhancedUserInterface: .disabled), toggles: [false]),
        .init(failures: [false: .unansweredMayHaveRun], toggles: [false, true]), .init(failures: [true: .unansweredMayHaveRun], toggles: [false, true]),
        .init(read: .success(adjusted), toggles: [false, true], outcome: .applied(adjusted)), .init(read: .failure(.unanswered), toggles: [false, true], outcome: .failure(.unanswered)),
        .init(failures: [false: .refused], written: [], toggles: [false], outcome: .failure(.refused))
    ]

    private static let delays: [Duration] = [.milliseconds(5), .milliseconds(12)]
    private static let refused = CGRect(origin: target.origin, size: CGSize(width: 292, height: 100))

    private static let lateSizes: [(delays: [Duration], shown: CGRect, until: Duration, elapsed: Duration, writes: Int, outcome: FrameWriteOutcome)] = [
        (delays, held, .milliseconds(5), .milliseconds(5), 1, .applied(target)), (delays, held, .milliseconds(17), .milliseconds(17), 2, .applied(target)),
        (delays, held, .seconds(1), .milliseconds(17), 2, .failure(.readBack(.rect(held)))), ([], held, .seconds(1), .zero, 1, .failure(.readBack(.rect(held)))),
        (delays, refused, .seconds(1), .zero, 1, .failure(.readBack(.rect(refused))))
    ]

    private static let arrivals: [(waits: [Int], widths: [Double], resizes: Int, final: CGRect, elapsed: Int)] = [
        ([5, 12], [100, 200, 300], 1, target, 17), ([5, 12], [100, 100, 292], 2, CGRect(x: 208, y: 40, width: 292, height: 100), 17),
        ([5, 12], [100, 100, 100], 2, CGRect(x: 400, y: 40, width: 100, height: 100), 17), ([5, 12, 8], [100, 200, 100, 292], 1, CGRect(x: 208, y: 40, width: 292, height: 100), 25)
    ]

    private static let dockStart = CGRect(x: 690, y: 24, width: 750, height: 876)
    private static let dockTarget = CGRect(x: 690, y: 24, width: 690, height: 876)

    private static let recoveries: [(shown: Result<Bool, WindowServerError>, outcome: FrameWriteOutcome, toggles: [Bool], isPending: Bool)] = [
        (.success(false), .applied(target), [false, true, true], false), (.success(true), .applied(target), [false, true, false, true], false),
        (.failure(.unanswered), .failure(.unanswered), [false, true], true)
    ]

    private static let overlaps: [(id: CGWindowID, ticks: Int, outcome: FrameWriteOutcome, order: [CGWindowID])] = [(1, 0, .superseded, [1, 1]), (2, 1, .applied(target), [1, 1, 2, 2, 1, 1])]

    private let windows = Windows()

    // --- [REQUESTS]

    @Test func onlyTheLastRequestForAWindowIsLookedUpAndARefusedOneIsNeverSent() async throws {
        let looked = Recorded<[CGWindowID]>()
        let connection = try ServerConnection(
            transport: ServerTransport(windows: { _, selection, _, _ in
                switch selection {
                case .ids(let ids): looked.append(ids)
                case .all, .onscreen, .above, .below: ()
                }
                return [1, 2].map { id in WindowRecord(id: id, ownerPID: .max, bounds: start) }
            }))
        defer { await connection.finish() }
        let flat = CGRect(x: 0, y: 0, width: 0, height: 100)
        let requests = [request, FrameWriteRequest(windowID: 2, pid: .max - 1, targetFrame: target), FrameWriteRequest(windowID: 1, pid: .max, targetFrame: flat)]
        let report = await connection.setFrames(requests, in: [])
        expectNoDifference(report.outcomes, [1: .failure(.invalidValue(.rect(flat))), 2: .failure(.absent)])
        expectNoDifference(looked.elements, [[1, 2]])
    }

    // --- [WRITES]

    @Test(arguments: Self.writeCases) func writesSuspendAndRestoreTheEnhancedInterfaceAroundTheirAttributes(row: WriteCase) async {
        windows.state.withLock { $0.frames[1] = row.initial }
        let writer = windows.writer(enhanced: row.enhanced, assistive: row.assistive, failures: row.failures, read: { frame throws(WindowServerError) in try row.read?.get() ?? frame })
        let report = await writer.write([request], policy: row.policy, displays: [])
        let state = windows.state.withLock(\.self)
        expectNoDifference(report.outcomes, [1: row.outcome])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(state.writes.map(\.action), row.written)
        expectNoDifference(state.toggles.map(\.enabled), row.toggles)
    }

    @Test func batchWritesEachWindowInOrderWithOneEnhancedInterfaceCycle() async {
        let second = FrameWriteRequest(windowID: 2, pid: .max, targetFrame: adjusted)
        let report = await windows.writer(enhanced: .success(true)).write([request, second], policy: .init(mode: .positionThenSize), displays: [])
        let state = windows.state.withLock(\.self)
        expectNoDifference(report.outcomes, [1: .applied(target), 2: .applied(adjusted)])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(state.writes.map(\.id), [1, 1, 2, 2])
        expectNoDifference(state.toggles.map(\.enabled), [false, true])
    }

    // --- [ANIMATION]

    @Test func aWindowWithoutAStartLandsFirstAndTheMovingWindowIsReadBackOnlyAtItsTarget() async {
        let other = FrameWriteRequest(windowID: 2, pid: .max, targetFrame: start)
        let report = await windows.writer().write(
            [request, other], from: [1: start], motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [], clock: HeldClock())
        let state = windows.state.withLock(\.self)
        let positions = state.writes.compactMap { write -> CGFloat? in
            switch write.action {
            case .position(let point): point.x.rounded()
            default: nil
            }
        }
        expectNoDifference(report.outcomes, [1: .applied(target), 2: .applied(start)])
        expectNoDifference(state.reads, [2, 1])
        expectNoDifference(state.writes.map(\.id), [2, 2, 1, 1, 1, 1, 1, 1, 1, 1])
        expectNoDifference(state.writes.prefix(2).map(\.action), [.position(start.origin), .size(start.size)])
        expectNoDifference(positions, [0, 50, 100, 150, 200])
    }

    // --- [LATE_SIZES]

    @Test(arguments: [(CGFloat(0), CGFloat(200)), (1, 400)]) func aFixedWidthIsAlignedWithoutWaitingForAnotherSize(alignment: CGFloat, x: CGFloat) async {
        let clock = HeldClock()
        let began = clock.now
        windows.state.withLock { $0.frames[1] = start }
        let writer = windows.writer(resize: { frame, _ in frame.size }, resizable: false)
        let placement = Desktop.WindowPlacement(frame: target, bounds: CGRect(x: 0, y: 0, width: 600, height: 300), alignment: CGPoint(x: alignment, y: 0))
        let aligned = FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target, placement: placement)
        let report = await writer.write([aligned], from: [1: start], policy: .init(mode: .positionThenSize, settlingDelays: Self.delays), displays: [], clock: clock)
        let final = CGRect(x: x, y: 40, width: 100, height: 100)
        expectNoDifference(report.outcomes, [1: .applied(final)])
        expectNoDifference(windows.state.withLock(\.writes).map(\.action), [.position(target.origin), .size(target.size)] + (x == 200 ? [] : [.position(final.origin)]))
        expectNoDifference(began.duration(to: clock.now), .zero)
    }

    @Test(arguments: Self.lateSizes) func aSizeIsRetriedOnlyWhileTheWindowStillShowsItsStartingSize(
        delays: [Duration], shown: CGRect, until: Duration, elapsed: Duration, writes: Int, outcome: FrameWriteOutcome
    ) async {
        let clock = HeldClock()
        let began = clock.now
        let available = began.advanced(by: until)
        let writer = windows.writer(read: { frame in
            switch clock.now {
            case ..<available: CGRect(origin: frame.origin, size: shown.size)
            default: frame
            }
        })
        let report = await writer.write([request], from: [1: start], policy: .init(mode: .positionThenSize, settlingDelays: delays), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: outcome])
        expectNoDifference(windows.state.withLock(\.writes).count { $0.action == .size(target.size) }, writes)
        expectNoDifference(began.duration(to: clock.now), elapsed)
    }

    @Test(arguments: Self.arrivals) func aWindowAlignedToTheRightIsMovedOnceForTheWidthItSettlesAt(waits: [Int], widths: [Double], resizes: Int, final: CGRect, elapsed: Int) async {
        let clock = HeldClock()
        let began = clock.now
        let shown = Mutex(widths[...])
        let writer = windows.writer(read: { frame in
            let width = shown.withLock { held in held.count > 1 ? held.removeFirst() : held.first ?? 0 }
            return CGRect(origin: frame.origin, size: CGSize(width: width, height: frame.height))
        })
        let placement = Desktop.WindowPlacement(frame: target, bounds: CGRect(x: 0, y: 0, width: 600, height: 300), alignment: CGPoint(x: 1, y: 0))
        let aligned = FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target, placement: placement)
        let report = await writer.write([aligned], from: [1: start], policy: .init(mode: .positionThenSize, settlingDelays: waits.map { wait in .milliseconds(wait) }), displays: [], clock: clock)
        let actions = windows.state.withLock(\.writes).map(\.action)
        expectNoDifference(report.outcomes, [1: .applied(final)])
        let corrections: [WindowAccess.Action] = final == target ? [] : [.position(final.origin)]
        expectNoDifference(actions, [.position(target.origin)] + Array(repeating: .size(target.size), count: resizes) + corrections)
        expectNoDifference(began.duration(to: clock.now), .milliseconds(elapsed))
    }

    @Test(arguments: [(CGFloat(4), FrameWriteOutcome.applied(Self.dockTarget)), (0, .failure(.readBack(.rect(Self.dockStart))))]) func aWindowKeptTooWideBesideADockTakesItsWidthFromAPlaceAside(
        offset: CGFloat, outcome: FrameWriteOutcome
    ) async {
        let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 24, width: 1380, height: 876))
        let (start, target) = (Self.dockStart, Self.dockTarget)
        windows.state.withLock { $0.frames[1] = start }
        let writer = windows.writer(resize: { frame, requested in
            switch frame.origin {
            case target.origin: frame.size
            default: requested
            }
        })
        let report = await writer.write(
            [FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target)], from: [1: start], policy: .init(settlingDelays: [], dockRetryOffset: offset), displays: [display])
        expectNoDifference(report.outcomes, [1: outcome])
    }

    // --- [ENHANCED_INTERFACE]

    @Test func aStalledAnimationGivesTheInterfaceBack() async {
        let clock = HeldClock()
        let stalled = clock.now.advanced(by: .milliseconds(20))
        let worker = ProcessRequests(pid: .max, stall: { clock.now >= stalled ? .seconds(2) : nil })
        let report = await windows.writer(enhanced: .success(true), workers: { _ in worker }).write(
            [request], from: [1: start], motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [], clock: clock)
        let toggles = windows.state.withLock(\.toggles)
        expectNoDifference(report.outcomes, [1: .failure(.unresponsive(stall: .seconds(2)))])
        expectNoDifference(toggles.map(\.enabled), [false, true])
        expectNoDifference(toggles.map(\.after), [0, 2])
    }

    @Test(arguments: Self.recoveries) func anInterfaceNotGivenBackIsOwedUntilALaterWriteConfirmsIt(
        shown: Result<Bool, WindowServerError>, outcome: FrameWriteOutcome, toggles: [Bool], isPending: Bool
    ) async {
        let worker = ProcessRequests(pid: .max)
        let assistance = ApplicationAssistance(worker)
        defer { assistance.relinquish() }
        let policy = FrameWritePolicy(mode: .positionThenSize)
        let refused = await windows.writer(enhanced: .success(true), failures: [true: .refused], workers: { _ in worker }).write([request], policy: policy, displays: [])
        expectNoDifference(refused.outcomes, [1: .applied(target)])
        expectNoDifference(refused.restorationFailures, [.max: .refused])
        expectNoDifference([assistance.isSuspended, assistance.restorationPending], [false, true])
        let later = await windows.writer(enhanced: shown, workers: { _ in worker }).write([request], policy: policy, displays: [])
        expectNoDifference(later.outcomes, [1: outcome])
        expectNoDifference(later.restorationFailures, [:])
        expectNoDifference(windows.state.withLock(\.toggles).map(\.enabled), toggles)
        expectNoDifference([assistance.isSuspended, assistance.restorationPending], [false, isPending])
    }

    @Test(arguments: [(true, [false]), (false, [false, true])]) func onlyTheOwningSessionCanReleaseASuspendedSetting(shared: Bool, toggles: [Bool]) async {
        let worker = ProcessRequests(pid: .max)
        let session = ApplicationAssistance(shared ? worker : ProcessRequests(pid: .max))
        let clock = HeldClock { _ in try await session.withLock { session.relinquish() } }
        let report = await windows.writer(enhanced: .success(true), workers: { _ in worker }).write(
            [request], from: [1: start], motion: .eased(.linear, over: .milliseconds(20), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: .applied(target)])
        expectNoDifference(windows.state.withLock(\.toggles).map(\.enabled), toggles)
    }

    // --- [OVERLAPS]

    @Test(.timeLimit(.minutes(1)), arguments: Self.overlaps) func aLaterWriteInterruptsOnlyItsOwnWindowAndSharesTheSuspensionUntilTheAnimationEnds(
        id: CGWindowID, ticks: Int, outcome: FrameWriteOutcome, order: [CGWindowID]
    ) async throws {
        let writer = windows.writer(enhanced: .success(true))
        let (pauses, pause) = Call<Duration, Void>.held()
        let policy = FrameWritePolicy(mode: .positionThenSize)
        async let original = writer.write(
            [request], from: [1: start], motion: .eased(.linear, over: .milliseconds(20), every: .milliseconds(10)), policy: policy, displays: [], clock: HeldClock(pause: pause))
        await pauses.prefix(ticks).forEach { $0.answer() }
        let held = try #require(await pauses.first { _ in true })
        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let later = await writer.write([FrameWriteRequest(windowID: id, pid: .max, targetFrame: replacement)], policy: policy, displays: [])
        let during = windows.state.withLock(\.self)
        held.answer()
        let animated = await original
        let final = windows.state.withLock(\.self)
        expectNoDifference(later.outcomes, [id: .applied(replacement)])
        expectNoDifference(later.restorationFailures, [:])
        expectNoDifference(during.writes.suffix(2).map(\.action), [.position(replacement.origin), .size(replacement.size)])
        expectNoDifference(during.toggles.map(\.enabled), [false])
        expectNoDifference(animated.outcomes, [1: outcome])
        expectNoDifference(animated.restorationFailures, [:])
        expectNoDifference(final.writes.map(\.id), order)
        expectNoDifference(final.toggles.map(\.enabled), [false, true])
        expectNoDifference(final.toggles.map(\.after), [0, order.count])
    }

    @Test(.timeLimit(.minutes(1))) func anAppThatAnswersIsReportedWhileAnotherStillHangs() async {
        let first = Deferred<[CGWindowID], Never>()
        let hung = ProcessRequests(
            pid: .max,
            stall: {
                _ = first.wait()
                return nil
            })
        let ready = ProcessRequests(pid: hung.pid - 1)
        let writer = windows.writer(workers: { pid in pid == hung.pid ? hung : ready })
        let requests = [request, FrameWriteRequest(windowID: 2, pid: ready.pid, targetFrame: target)]
        let report = await withTaskCancellationHandler {
            await writer.write(requests, displays: []) { settled in first.resolve(Array(settled.outcomes.keys)) }
        } onCancel: {
            first.resolve([])
        }
        let settled = await first.outcome()
        expectNoDifference(settled, .success([2]))
        expectNoDifference(report.outcomes, [1: .applied(target), 2: .applied(target)])
    }
}
