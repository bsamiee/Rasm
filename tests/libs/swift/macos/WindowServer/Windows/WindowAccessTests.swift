internal import AccessibilityControl
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import SwiftUI
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing
internal import os

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Windows: Sendable {
    var frames: [CGWindowID: CGRect] = [:]
    var writes: [(id: CGWindowID, action: WindowAccess.Action)] = []
    var reads: [CGWindowID] = []
    var toggles: [(pid: pid_t, enabled: Bool, after: Int)] = []
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowAccessTests: Sendable {
    private let windows = OSAllocatedUnfairLock(initialState: Windows())

    private func writer(
        enhanced: Bool = false, assistive: Bool = false, failures: [Bool: WindowServerError] = [:], read: @escaping @Sendable (CGRect) throws(WindowServerError) -> CGRect = { $0 },
        resize: @escaping @Sendable (CGRect, CGSize) -> CGSize = { _, size in size }, workers: (@Sendable (pid_t) throws(WindowServerError) -> ProcessRequests)? = nil
    ) -> FrameWriter {
        let access = WindowAccess(
            frame: { id, _ throws(WindowServerError) in
                let frame = windows.withLock { state in
                    state.reads.append(id)
                    return state.frames[id]
                }
                return try frame.map(read)
            }, isSettable: { _, _, _ in true },
            send: { action, id, _ in
                windows.withLock { state in
                    state.writes.append((id, action))
                    let frame = state.frames[id] ?? .zero
                    state.frames[id] =
                        switch action {
                        case .position(let origin): CGRect(origin: origin, size: frame.size)
                        case .size(let size): CGRect(origin: frame.origin, size: resize(frame, size))
                        case .raise, .system: state.frames[id]
                        }
                }
            }, enhancedUserInterface: { pid in windows.withLock { $0.toggles.last { $0.pid == pid && failures[$0.enabled] == nil }?.enabled ?? enhanced } },
            setEnhancedUserInterface: { enabled, pid throws(WindowServerError) in
                windows.withLock { state in state.toggles.append((pid, enabled, state.writes.count)) }
                switch failures[enabled] {
                case let failure?: throw failure
                case nil: break
                }
            }, workers: workers)
        return FrameWriter(accessor: access, isAssistiveTechnologyActive: { assistive })
    }

    // --- [TABS]

    @Test func tabsShownInTurnUnderOneBarAreOneGroupUntilOneIsTornOff() {
        var tabs = TabGroups<String>(capacity: 8)
        let shown = [1, 2, 3].map { (id: CGWindowID) in tabs.settle([id: .shown("first")], of: [id]) }
        expectNoDifference(shown, [[[1]], [[1, 2]], [[1, 2, 3]]])
        expectNoDifference(tabs.settle([1: .shown("first"), 3: .absent], of: [1, 3]), [[1, 2]])
        expectNoDifference(Set(tabs.settle([1: .shown("first"), 2: .shown("second")], of: [1, 2])), [[1], [2]])
    }

    @Test func windowsOfAnAppAreAskedForTheirTabsAgainOnlyOnceItListsOthers() {
        var tabs = TabGroups<String>(capacity: 8)
        _ = tabs.settle([1: .shown("first")], of: [1, 2])
        expectNoDifference(tabs.bars(of: [1, 2]), [1: .shown("first")])
        expectNoDifference(tabs.bars(of: [1, 3]), [:])
    }

    private static let tabKeys: [(shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: String], expected: [CGWindowID: String])] = [
        ([[1]], [], [1: "a", 2: "a"], [1: "a", 2: "a"]), ([[1], [2]], [], [1: "a", 2: "a"], [1: "a", 2: "2"]), ([[1], [2]], [], [1: "a", 2: "a", 3: "a"], [1: "a", 2: "2", 3: "3"]),
        ([], [1], [1: "a", 2: "a", 3: "a"], [2: "a", 3: "a"]), ([[1, 3]], [], [1: "a", 2: "b", 3: "b"], [1: "b", 2: "b", 3: "b"]),
        ([[1, 3], [2]], [], [1: "a", 2: "b", 3: "b"], [1: "a", 2: "b", 3: "a"]), ([[1, 9]], [], [:], [1: "1"])
    ]

    @Test(arguments: Self.tabKeys) func aBarAWindowShowsWinsOverTheGroupItWasLastSeenIn(
        shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: String], expected: [CGWindowID: String]
    ) { expectNoDifference(TabGroups<String>.keys(of: shown, apart: separate, in: [1, 2, 3], retaining: prior), expected) }

    // --- [HIDDEN_WINDOWS]

    private static let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(71), 6: .part, 9: .window(72)]

    @Test func aSearchForAWindowTheAppDoesNotListGoesOnWhereItLastAnswered() {
        var asked: [UInt64] = []
        var hidden = HiddenWindows(capacity: 8)
        let now = ContinuousClock().systemEpoch
        let retry = now.advanced(by: .seconds(5))
        let search = { (id: CGWindowID, first: UInt64, limit: Int) in
            HiddenWindows.walk(for: id, from: first, limit: limit) { number, _ in
                asked.append(number)
                return Self.elements[number] ?? .nothing
            }
        }
        expectNoDifference(hidden.lookup(71, at: now), .unknown(from: 0))
        hidden.record(search(71, 0, 100), for: 71, retryingAt: retry)
        expectNoDifference([70, 71, 72].map { id in hidden.lookup(id, at: now) }, [.known(2), .known(5), .unknown(from: 6)])
        hidden.record(search(72, 6, 2), for: 72, retryingAt: retry)
        expectNoDifference([now, retry].map { instant in hidden.lookup(72, at: instant) }, [.resting, .unknown(from: 7)])
        hidden.record(search(72, 7, 100), for: 72, retryingAt: retry)
        expectNoDifference(hidden.lookup(72, at: now), .known(9))
        expectNoDifference(asked, [0, 1, 2, 3, 4, 5, 6, 7, 7, 8, 9])
    }

    @Test func anAppThatStopsAnsweringEndsTheSearch() {
        let answers = Self.elements.merging([3: .silence]) { _, silence in silence }
        let walked = HiddenWindows.walk(for: 71, from: 0, limit: .max) { number, _ in answers[number] ?? .nothing }
        expectNoDifference(walked.found, [70: 2])
        expectNoDifference(walked.next, 3)
    }

    // --- [FRAMES]

    private static let start = CGRect(x: 0, y: 0, width: 100, height: 100)
    private static let target = CGRect(x: 200, y: 40, width: 300, height: 100)
    private static let request = FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target)
    private static let adjusted = target.insetBy(dx: 1, dy: 1)
    private static let held = CGRect(origin: target.origin, size: start.size)

    struct WriteCase: Sendable {
        var policy = FrameWritePolicy(mode: .positionThenSize)
        var initial: CGRect?
        var enhanced = true
        var assistive = false
        var failures: [Bool: WindowServerError] = [:]
        var read: Result<CGRect, WindowServerError>?
        var written: [WindowAccess.Action] = [.position(WindowAccessTests.target.origin), .size(WindowAccessTests.target.size)]
        var toggles: [Bool] = []
        var outcome = FrameWriteOutcome.applied(WindowAccessTests.target)
    }

    private static let writeCases: [WriteCase] = [
        .init(policy: .init(), initial: CGRect(origin: start.origin, size: target.size), written: [.position(target.origin)], toggles: [false, true]),
        .init(policy: .init(), initial: held, written: [.size(target.size)], toggles: [false, true]),
        .init(policy: .init(mode: .tripleSet), written: [.size(target.size), .position(target.origin), .size(target.size)], toggles: [false, true]), .init(enhanced: false),
        .init(policy: .init(mode: .sizeThenPosition), assistive: true, written: [.size(target.size), .position(target.origin)]),
        .init(policy: .init(mode: .positionThenSize, enhancedUserInterface: .kept)), .init(policy: .init(mode: .positionThenSize, enhancedUserInterface: .disabled), toggles: [false]),
        .init(failures: [false: .unanswered], toggles: [false]), .init(read: .success(adjusted), toggles: [false, true], outcome: .applied(adjusted)),
        .init(read: .failure(.unanswered), toggles: [false, true], outcome: .failure(.unanswered)), .init(failures: [false: .refused], written: [], toggles: [false], outcome: .failure(.refused))
    ]

    @Test(arguments: Self.writeCases) func writesSuspendAndRestoreTheEnhancedInterfaceAroundTheirAttributes(row: WriteCase) async {
        windows.withLock { $0.frames[1] = row.initial }
        let writer = writer(enhanced: row.enhanced, assistive: row.assistive, failures: row.failures, read: { frame throws(WindowServerError) in try row.read?.get() ?? frame })
        let report = await writer.write([Self.request], policy: row.policy, displays: [])
        let state = windows.withLock(\.self)
        expectNoDifference(report.outcomes, [1: row.outcome])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(state.writes.map(\.action), row.written)
        expectNoDifference(state.toggles.map(\.enabled), row.toggles)
    }

    @Test func batchWritesTheLastFrameOfEachWindowInTheOrderGiven() async {
        let second = FrameWriteRequest(windowID: 2, pid: .max, targetFrame: Self.adjusted)
        let requests = [FrameWriteRequest(windowID: 1, pid: .max, targetFrame: Self.start), second, Self.request]
        let report = await writer(enhanced: true).write(requests, policy: .init(mode: .positionThenSize), displays: [])
        let state = windows.withLock(\.self)
        expectNoDifference(report.outcomes, [1: .applied(Self.target), 2: .applied(Self.adjusted)])
        expectNoDifference(report.restorationFailures, [:])
        expectNoDifference(state.writes.map(\.id), [1, 1, 2, 2])
        expectNoDifference(state.toggles.map(\.enabled), [false, true])
    }

    @Test(arguments: [
        (FrameMotion.instant, [Double]()), (.eased(.easeOut, over: .milliseconds(40), every: .milliseconds(16)), [0.571, 0.938]), (.eased(over: .nanoseconds(5), every: .zero), []),
        (.eased(over: .zero), [])
    ]) func motionStepsAlongThePublishedCurve(motion: FrameMotion, expected: [Double]) async {
        let steps = await Array(motion.steps(clock: HeldClock()))
        expectNoDifference(steps.map { step in (step * 1_000).rounded() / 1_000 }, expected)
    }

    @Test(arguments: [(Duration.zero, 0.0), (.milliseconds(45), 0.25), (.milliseconds(180), 1), (.seconds(9), 1), (.milliseconds(-5), 0)]) func aMotionIsAtOneOnceItsTimeHasPassed(
        elapsed: Duration, expected: Double
    ) {
        expectNoDifference(FrameMotion.eased(.linear).progress(after: elapsed), expected)
        expectNoDifference(FrameMotion.instant.progress(after: elapsed), 1)
    }

    @Test(.timeLimit(.minutes(1))) func aMotionPacedByTheDisplayEndsWithItsTimeWhateverTheDisplayDoes() async {
        let clock = HeldClock()
        let started = clock.now
        let steps = await Array(FrameMotion.eased(.linear, over: .milliseconds(40)).steps(clock: clock))
        expectNoDifference(started.duration(to: clock.now), .milliseconds(40))
        #expect(steps.allSatisfy { step in (0..<1).contains(step) })
    }

    @Test func aWindowWithoutAStartLandsFirstAndTheMovingWindowIsReadBackOnlyAtItsTarget() async {
        let other = FrameWriteRequest(windowID: 2, pid: .max, targetFrame: Self.start)
        let report = await writer().write(
            [Self.request, other], from: [1: Self.start], motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [],
            clock: HeldClock())
        let state = windows.withLock(\.self)
        let positions = state.writes.compactMap { write -> CGFloat? in
            switch write.action {
            case .position(let point): point.x.rounded()
            default: nil
            }
        }
        expectNoDifference(report.outcomes, [1: .applied(Self.target), 2: .applied(Self.start)])
        expectNoDifference(state.reads, [2, 1])
        expectNoDifference(state.writes.map(\.id), [2, 2, 1, 1, 1, 1, 1, 1, 1, 1])
        expectNoDifference(state.writes.prefix(2).map(\.action), [.position(Self.start.origin), .size(Self.start.size)])
        expectNoDifference(positions, [0, 50, 100, 150, 200])
    }

    private static let delays: [Duration] = [.milliseconds(5), .milliseconds(12)]
    private static let refused = CGRect(origin: target.origin, size: CGSize(width: 292, height: 100))
    private static let lateSizes: [(delays: [Duration], shown: CGRect, until: Duration, elapsed: Duration, writes: Int, outcome: FrameWriteOutcome)] = [
        (delays, held, .milliseconds(5), .milliseconds(5), 1, .applied(target)), (delays, held, .milliseconds(17), .milliseconds(17), 2, .applied(target)),
        (delays, held, .seconds(1), .milliseconds(17), 2, .failure(.readBack(.rect(held)))), ([], held, .seconds(1), .zero, 1, .failure(.readBack(.rect(held)))),
        (delays, refused, .seconds(1), .zero, 1, .failure(.readBack(.rect(refused))))
    ]

    @Test(arguments: Self.lateSizes) func aSizeIsRetriedOnlyWhileTheWindowStillShowsItsStartingSize(
        delays: [Duration], shown: CGRect, until: Duration, elapsed: Duration, writes: Int, outcome: FrameWriteOutcome
    ) async {
        let clock = HeldClock()
        let began = clock.now
        let available = began.advanced(by: until)
        let writer = writer(read: { frame in
            switch clock.now {
            case ..<available: CGRect(origin: frame.origin, size: shown.size)
            default: frame
            }
        })
        let report = await writer.write([Self.request], from: [1: Self.start], policy: .init(mode: .positionThenSize, settlingDelays: delays), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: outcome])
        expectNoDifference(windows.withLock(\.writes).count { $0.action == .size(Self.target.size) }, writes)
        expectNoDifference(began.duration(to: clock.now), elapsed)
    }

    private static let dockStart = CGRect(x: 690, y: 24, width: 750, height: 876)
    private static let dockTarget = CGRect(x: 690, y: 24, width: 690, height: 876)

    @Test(arguments: [(CGFloat(4), FrameWriteOutcome.applied(Self.dockTarget)), (0, .failure(.readBack(.rect(Self.dockStart))))]) func aWindowKeptTooWideBesideADockTakesItsWidthFromAPlaceAside(
        offset: CGFloat, outcome: FrameWriteOutcome
    ) async {
        let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 24, width: 1380, height: 876))
        let (start, target) = (Self.dockStart, Self.dockTarget)
        windows.withLock { $0.frames[1] = start }
        let writer = writer(resize: { frame, requested in
            switch frame.origin {
            case target.origin: frame.size
            default: requested
            }
        })
        let report = await writer.write(
            [FrameWriteRequest(windowID: 1, pid: .max, targetFrame: target)], from: [1: start], policy: .init(settlingDelays: [], dockRetryOffset: offset), displays: [display])
        expectNoDifference(report.outcomes, [1: outcome])
    }

    @Test(arguments: [WindowServerError?.none, .refused]) func aStalledAnimationReportsAnyFailureToRestoreTheInterfaceSeparately(restoration: WindowServerError?) async {
        let clock = HeldClock()
        let stalled = clock.now.advanced(by: .milliseconds(20))
        let worker = ProcessRequests(
            pid: .max,
            stall: {
                switch clock.now {
                case stalled...: .seconds(2)
                default: nil
                }
            })
        let writer = writer(enhanced: true, failures: restoration.map { [true: $0] } ?? [:], workers: { _ in worker })
        let report = await writer.write(
            [Self.request], from: [1: Self.start], motion: .eased(.linear, over: .milliseconds(40), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [], clock: clock)
        let state = windows.withLock(\.self)
        expectNoDifference(report.outcomes, [1: .failure(.unresponsive(stall: .seconds(2)))])
        expectNoDifference(report.restorationFailures, restoration.map { [worker.pid: $0] } ?? [:])
        expectNoDifference(state.toggles.map(\.enabled), [false, true])
        expectNoDifference(state.toggles.map(\.after), [0, 2])
    }

    @Test(arguments: [(true, [false]), (false, [false, true])]) func onlyTheOwningSessionCanReleaseASuspendedSetting(shared: Bool, toggles: [Bool]) async {
        let worker = ProcessRequests(pid: .max)
        let session = ApplicationAssistance(shared ? worker : ProcessRequests(pid: .max))
        let clock = HeldClock { _ in try await session.withLock { () async throws(CancellationError) in session.relinquish() } }
        let report = await writer(enhanced: true, workers: { _ in worker }).write(
            [Self.request], from: [1: Self.start], motion: .eased(.linear, over: .milliseconds(20), every: .milliseconds(10)), policy: .init(mode: .positionThenSize), displays: [], clock: clock)
        expectNoDifference(report.outcomes, [1: .applied(Self.target)])
        expectNoDifference(windows.withLock(\.toggles).map(\.enabled), toggles)
    }

    private static let overlaps: [(id: CGWindowID, ticks: Int, outcome: FrameWriteOutcome, order: [CGWindowID])] = [(1, 0, .superseded, [1, 1]), (2, 1, .applied(target), [1, 1, 2, 2, 1, 1])]

    @Test(.timeLimit(.minutes(1)), arguments: Self.overlaps) func aLaterWriteInterruptsOnlyItsOwnWindowAndSharesTheSuspensionUntilTheAnimationEnds(
        id: CGWindowID, ticks: Int, outcome: FrameWriteOutcome, order: [CGWindowID]
    ) async throws {
        let writer = writer(enhanced: true)
        let (pauses, pause) = Call<Duration, Void>.held()
        let policy = FrameWritePolicy(mode: .positionThenSize)
        async let original = writer.write(
            [Self.request], from: [1: Self.start], motion: .eased(.linear, over: .milliseconds(20), every: .milliseconds(10)), policy: policy, displays: [], clock: HeldClock(pause: pause))
        await pauses.prefix(ticks).forEach { $0.answer() }
        let held = try #require(await pauses.first { _ in true })
        let replacement = CGRect(x: 500, y: 500, width: 300, height: 200)
        let later = await writer.write([FrameWriteRequest(windowID: id, pid: .max, targetFrame: replacement)], policy: policy, displays: [])
        let during = windows.withLock(\.self)
        held.answer()
        let animated = await original
        let final = windows.withLock(\.self)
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
        let workers = [hung.pid: hung, ready.pid: ready]
        let writer = writer(workers: { pid throws(WindowServerError) in
            switch workers[pid] {
            case let worker?: worker
            case nil: throw .noSuchProcess
            }
        })
        let requests = [Self.request, FrameWriteRequest(windowID: 2, pid: ready.pid, targetFrame: Self.target)]
        let report = await withTaskCancellationHandler {
            await writer.write(requests, displays: []) { settled in first.resolve(Array(settled.outcomes.keys)) }
        } onCancel: {
            first.resolve([])
        }
        let settled = await first.outcome()
        expectNoDifference(settled, .success([2]))
        expectNoDifference(report.outcomes, [1: .applied(Self.target), 2: .applied(Self.target)])
    }

    // --- [FOCUS]

    private static let applications: [(path: String?, name: String?, isWine: Bool)] = [
        ("/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine64-preloader", nil, true), ("/private/tmp/winetemp-41/Game.exe", nil, true),
        ("/Applications/Safari.app/Contents/MacOS/Safari", "Wine Cellar", false), (nil, "Wine", true), (nil, "Safari", false), (nil, nil, false)
    ]

    @Test(arguments: Self.applications) func anAppRunningThroughWineIsToldByItsFileAndByItsNameOnlyWithoutOne(path: String?, name: String?, isWine: Bool) {
        expectNoDifference(ApplicationSigns.wine.match(executable: path.map { URL(filePath: $0) }, name: name), isWine)
    }

    enum FocusStep: Equatable, Sendable {
        case keyFocus(ProcessSerial, CGWindowID, isGained: Bool)
        case wait(Duration)
        case front(ProcessSerial, CGWindowID)
        case send(WindowAccess.Action, CGWindowID, pid_t)
    }

    private static let owner = ProcessSerial(number: 153)
    private static let handoffs: [(handoff: Duration?, raises: Bool, steps: [FocusStep])] = [
        (.milliseconds(12), true, [.keyFocus(owner, 7, isGained: false), .wait(.milliseconds(12)), .keyFocus(owner, 11, isGained: true), .front(owner, 11), .send(.raise, 11, .max)]),
        (nil, true, [.front(owner, 11), .send(.raise, 11, .max)]), (nil, false, [.front(owner, 11)])
    ]

    @Test(arguments: Self.handoffs) func theKeyboardIsHandedOverBeforeTheWindowComesForward(handoff: Duration?, raises: Bool, steps: [FocusStep]) async throws {
        let taken = Mutex<[FocusStep]>([])
        let take: @Sendable (FocusStep) -> Void = { step in taken.withLock { $0.append(step) } }
        let serials: [pid_t: ProcessSerial] = [.max: Self.owner]
        let driver = FocusDriver(
            serial: { serials[$0] }, postKeyFocus: { serial, windowID, isGained in take(.keyFocus(serial, windowID, isGained: isGained)) },
            focusKeyWindow: { serial, windowID, _, _ in take(.front(serial, windowID)) })
        let access = WindowAccess(
            frame: { _, _ in nil }, isSettable: { _, _, _ in false }, send: { action, id, pid in take(.send(action, id, pid)) }, enhancedUserInterface: { _ in false },
            setEnhancedUserInterface: { _, _ in })
        try await driver.focus(11, of: .max, through: access, raises: raises, replacing: 7, handoff: handoff, clock: HeldClock { delay in take(.wait(delay)) })
        expectNoDifference(taken.withLock(\.self), steps)
    }
}
