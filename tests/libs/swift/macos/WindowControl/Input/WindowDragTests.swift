internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct WindowDragTests {
    private static let window = WindowSnapshot(77, pid: 700, frame: CGRect(x: 100, y: 100, width: 500, height: 400))
    private let double: InMemoryEventTap
    private let router: EventTapRouter

    init() throws { (double, router) = try Self.started() }

    private static func started(_ policy: DragMonitorPolicy = DragMonitorPolicy()) throws -> (double: InMemoryEventTap, router: EventTapRouter) {
        let (double, router) = try InMemoryEventTap.started(EventTapPolicy(triggerModifiers: [], triggerButtons: [], drag: policy))
        router.update { context in
            context.windows = [window.record()]
            context.desktop.projection.windows = [window.id: window]
            context.desktop.projection.displays = [primaryDisplay]
            context.desktop.projection.surfaces = [1: primarySurface]
        }
        return (double, router)
    }

    private func drag(_ double: InMemoryEventTap? = nil, from start: CGPoint, through points: CGPoint..., flags: CGEventFlags = []) throws -> [Bool] {
        let double = double ?? self.double
        return try [double.deliver(.mouse(.leftMouseDown, at: start, flags: flags))] + points.map { point in try double.deliver(.mouse(.leftMouseDragged, at: point, flags: flags)) }
    }

    private func hovers(_ double: InMemoryEventTap? = nil, during work: () throws -> Void) async rethrows -> [DragHoverEvent] {
        try await (double ?? self.double).events.delivered(during: work).compactMap { event in event[case: \.dragHover] }
    }

    // --- [ROUTING]

    @Test func aModifierDragIsKeptFromTheAppFromPressToRelease() async throws {
        let hovers = try await hovers {
            let routed = try drag(from: CGPoint(x: 300, y: 300), through: CGPoint(x: 330, y: 340), flags: .maskAlternate)
            expectNoDifference(try routed + [double.deliver(.mouse(.leftMouseUp, at: CGPoint(x: 330, y: 340)))], [true, true, true])
        }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .ended])
        expectNoDifference(Set(hovers.map(\.source.kind)), [.move])
        expectNoDifference(double.replays.elements, [])
    }

    @Test func anUnmodifiedAuxiliaryButtonCanMoveAWindow() async throws {
        let policy = DragMonitorPolicy(bindings: [DragBinding(.move, modifiers: [], button: .right)])
        let (double, router) = try Self.started(policy)
        let events = try await hovers(double) {
            let start = CGPoint(x: 300, y: 300)
            let end = CGPoint(x: 330, y: 340)
            let route = try [(CGEventType.rightMouseDown, start), (.rightMouseDragged, end), (.rightMouseUp, end)].map { kind, location in
                try double.deliver(.mouse(kind, at: location, button: .right))
            }
            expectNoDifference(route, [true, true, true])
        }
        expectNoDifference(events.map(\.phase), [.began, .changed, .ended])
        expectNoDifference(Set(events.map(\.source.button)), [.right])
        extendLifetime(router)
    }

    @Test(arguments: [CGEventFlags.maskAlternate, .maskCommand]) func aClickWithTheKeysOfADragReachesTheApp(flags: CGEventFlags) async throws {
        let hovers = try await hovers {
            _ = try drag(from: CGPoint(x: 300, y: 300), through: CGPoint(x: 302, y: 301), flags: flags)
            try double.deliver(.mouse(.leftMouseUp, at: CGPoint(x: 302, y: 301), flags: flags))
        }
        expectNoDifference(double.replays.elements, [.leftMouseDown, .leftMouseUp])
        expectNoDifference(hovers, [])
    }

    @Test(arguments: [true, false]) func aPressReturnsToTheAppWhenItsDragIsInterrupted(bySecureInput isSecured: Bool) throws {
        _ = try drag(from: CGPoint(x: 300, y: 300), flags: .maskAlternate)
        router.update { context in (context.secureInputActive, context.desktop.modalLayerActive) = (isSecured, !isSecured) }
        #expect(try !double.deliver(.mouse(.leftMouseUp, at: CGPoint(x: 300, y: 300), flags: .maskAlternate)))
        expectNoDifference(double.replays.elements, [.leftMouseDown])
    }

    @Test func aPressWithMoreKeysThanADragAsksForIsLeftToTheApp() throws {
        expectNoDifference(try drag(from: CGPoint(x: 300, y: 300), through: CGPoint(x: 330, y: 340), flags: [.maskAlternate, .maskShift]), [false, false])
    }

    @Test(arguments: [true, false]) func aDragFollowsTheDesktopItIsToldAboutUntilItsWindowIsOutOfReach(isGone: Bool) async throws {
        let hovers = try await hovers {
            _ = try drag(from: CGPoint(x: 101, y: 101), through: CGPoint(x: 130, y: 140))
            router.update { context in context.desktop.dropZones = [1: .alongside] }
            router.update { context in (context.windows, context.missionControlActive) = (isGone ? [] : context.windows, !isGone) }
            _ = try drag(from: CGPoint(x: 101, y: 101), through: CGPoint(x: 160, y: 140), flags: .maskAlternate)
        }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .changed, .cancelled])
        expectNoDifference(Set(hovers.map(\.source.kind)), [.resize(edges: [.left, .up])])
    }

    @Test func speedIsThatOfTheHandAndEndsWithItsMovement() async throws {
        let stream = double.events.stream()
        _ = try drag(from: CGPoint(x: 300, y: 110), through: CGPoint(x: 310, y: 110))
        let movement = double.now + .milliseconds(30)
        try double.deliver(.mouse(.leftMouseDragged, at: CGPoint(x: 420, y: 110)), after: .milliseconds(60), stamped: movement)
        double.wakes.resolve()
        let hovers = await Array(stream.compactMap { event in event[case: \.dragHover] }.prefix(4))
        expectNoDifference(hovers.map(\.velocity.dy), [0, 0, 0, 0])
        expectNoDifference(hovers.map { hover in hover.velocity.dx.rounded() }, [0, 0, 3_871, 0])
        expectNoDifference(hovers.last?.cursor, CGPoint(x: 420, y: 110))
    }

    // --- [CONFIRMATION]

    @Test(
        arguments: [
            (Self.window.record(at: Self.window.frame.offsetBy(dx: 40, dy: 20)), .ended), (Self.window.record(), .cancelled),
            (Self.window.record(at: Self.window.frame.offsetBy(dx: -40, dy: -10)), .cancelled), (WindowSnapshot(77, pid: 701, frame: Self.window.frame.offsetBy(dx: 40, dy: 20)).record(), .cancelled),
            (nil, .cancelled)
        ] as [(WindowRecord?, GesturePhase)]) func aDragOfTheSystemEndsWhereItsWindowFollowed(followed: WindowRecord?, phase: GesturePhase)
    {
        let ended = DragHoverEvent(source: DragSource(window: Self.window.record(), origin: CGPoint(x: 300, y: 110)), cursor: CGPoint(x: 340, y: 130), phase: .ended)
        expectNoDifference(ended.settled(by: followed).phase, phase)
    }

    @Test(arguments: [true, false]) func aDragNearTheTopOfAWindowCountsOnceTheWindowFollows(follows: Bool) {
        var (confirmation, reads) = (DragConfirmation(), 0)
        let start = AnyClock(HeldClock()).now
        let steps: [(phase: GesturePhase, milliseconds: Int)] = [(.began, 0), (.changed, 1), (.changed, 10), (.changed, 40), (.changed, 50), (.ended, 60)]
        let admitted = steps.flatMap { phase, milliseconds in
            let hover = DragHoverEvent(source: DragSource(window: Self.window.record(), origin: CGPoint(x: 300, y: 110)), cursor: CGPoint(x: 500, y: 110), phase: phase)
            return confirmation.accept(hover, at: start.advanced(by: .milliseconds(milliseconds)), askingEvery: .milliseconds(33)) {
                reads += 1
                return Self.window.record(at: Self.window.frame.offsetBy(dx: follows && milliseconds >= 30 ? 200 : 0, dy: 0))
            }
        }
        expectNoDifference(admitted.map(\.phase), follows ? [.began, .changed, .changed, .ended] : [])
        expectNoDifference(reads, 3)
    }

    // --- [TARGETS]

    @Test(arguments: [(true, [[0], [0, 1]], usableScreen), (false, [[0], [1]], rightHalf)] as [(Bool, [[Int]], CGRect)]) func aDragIntoTheNextZoneKeepsTheFirstWhereItMaySpan(
        spans: Bool, zones: [[Int]], frame: CGRect
    ) async throws {
        let (double, router) = try Self.started(DragMonitorPolicy(snapMode: .zones, enableMultiZoneSpanning: spans))
        router.update { context in context.desktop.zones = [1: ZoneLayout(name: "Columns", kind: .columns(count: 2)).resolved(in: usableScreen)] }
        let previews = try await hovers(double) { _ = try drag(double, from: CGPoint(x: 300, y: 110), through: CGPoint(x: 1_500, y: 400)) }.compactMap(\.zonePreview)
        expectNoDifference(previews.map { preview in preview.selections.flatMap(\.indices) }, zones)
        expectNoDifference(previews.last?.frame, frame)
    }

    @Test(arguments: [(200, false, .split(edge: .left)), (800, false, .split(edge: .right)), (500, false, .centerSwap), (500, true, .centerStack)] as [(Double, Bool, DropZone)])
    func aDropOntoAWindowSplitsItAtASideAndTakesItsCentre(x: Double, stacks: Bool, zone: DropZone) async throws {
        let (double, router) = try Self.started(DragMonitorPolicy(stackAtCenter: stacks))
        let other = WindowSnapshot(50, pid: 500, frame: CGRect(x: 0, y: 0, width: 1_000, height: 800))
        router.update { context in
            context.windows += [other.record()]
            context.desktop.projection.windows[other.id] = other
            context.desktop.dropZones = [1: .alongside]
        }
        let hovers = try await hovers(double) { _ = try drag(double, from: CGPoint(x: 300, y: 110), through: CGPoint(x: x, y: 400)) }
        expectNoDifference(hovers.last?.dropTarget?.zone, zone)
    }
}
