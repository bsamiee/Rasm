internal import AppKit
internal import CustomDump
internal import Desktop
internal import Fixtures
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let place = CGRect(x: 100, y: 100, width: 200, height: 120)

@MainActor final class SuppliedDrag: NSObject, NSDraggingInfo {
    let draggingSequenceNumber: Int
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var files: [URL] = []
    private(set) var enumerations = 0

    init(sequence: Int) { draggingSequenceNumber = sequence }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard = NSPasteboard.withUniqueName()

    isolated deinit { draggingPasteboard.releaseGlobally() }
    var draggingSource: Any? { nil }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to _: NSPoint) {}
    func resetSpringLoading() {}

    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions, for _: NSView?, classes _: [AnyClass], searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using visit: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
        enumerations += 1
        var stop: ObjCBool = false
        files.enumerated().reversed().forEach { index, file in
            let item = NSDraggingItem(pasteboardWriter: file as NSURL)
            unsafe visit(item, index, &stop)
        }
    }
}

private func session(onConsole: Bool = true, locked: Bool = false, asleep: Bool = false) -> LoginSession { LoginSession(onConsole: onConsole, locked: locked, asleep: asleep) }

// --- [TESTS] ---------------------------------------------------------------------------

struct PanelsTests {
    // --- [PLACEMENT]

    @MainActor
    @Test(
        arguments: [
            (.screen(.leading, inset: CGSize(width: 8, height: 0)), .leftToRight, CGPoint(x: -1592, y: 440)),
            (.screen(.leading, inset: CGSize(width: 8, height: 0)), .rightToLeft, CGPoint(x: -308, y: 440)),
            (.anchored(rect: CGRect(x: -900, y: 600, width: 100, height: 20), alignment: .leading, margin: 6), .leftToRight, CGPoint(x: -900, y: 394)),
            (.anchored(rect: CGRect(x: -900, y: 600, width: 100, height: 20), alignment: .leading, margin: 6), .rightToLeft, CGPoint(x: -1100, y: 394)),
            (.cursor(at: CGPoint(x: -20, y: 120)), .rightToLeft, CGPoint(x: -300, y: 80))
        ] as [(PanelPlacement, LayoutDirection, CGPoint)]) func aPanelStandsInsideTheScreenOnTheSideItsLanguageReadsFrom(placement: PanelPlacement, direction: LayoutDirection, origin: CGPoint) throws
    {
        let screen = WindowState(screenVisibleFrame: CGRect(x: -1600, y: 80, width: 1600, height: 920), backingScaleFactor: 2)
        let fitting = try #require(PanelPlacementResolver.fitting(placement, referenceScreen: nil, direction: direction, constrained: true, offscreen: screen))
        let size = CGSize(width: 300, height: 200)
        expectNoDifference(fitting.frame(size), CGRect(origin: origin, size: size))
    }

    @MainActor
    @Test(
        arguments: [
            (.bottom, 400, true, CGPoint(x: 400, y: 274)), (.top, 400, true, CGPoint(x: 400, y: 436)), (.leading, 400, true, CGPoint(x: 244, y: 355)), (.trailing, 400, true, CGPoint(x: 556, y: 355)),
            (.bottom, 10, true, CGPoint(x: 400, y: 46)), (.bottom, 10, false, CGPoint(x: 400, y: 0))
        ] as [(Edge, CGFloat, Bool, CGPoint)]) func anchoredPanelFlipsOrClampsAtTheScreenEdge(edge: Edge, y: CGFloat, flips: Bool, origin: CGPoint)
    {
        let frame = PanelPlacementResolver.resolveAnchored(
            anchorRect: CGRect(x: 450, y: y, width: 100, height: 30), size: place.size, edge: edge, margin: 6, flipIfOverflow: flips, visibleBounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        expectNoDifference(frame, CGRect(origin: origin, size: place.size))
    }

    // --- [NOTCH]

    @Test func anOpenNotchHangsFromTheTopOfTheScreenAroundItsHousing() {
        let notch = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), notchWidth: 180, notchHeight: 38, menuBarHeight: 38, expandedSize: CGSize(width: 420, height: 180))
        expectNoDifference(notch.expandedFrame(bleed: 4), CGRect(x: 546, y: 798, width: 420, height: 184))
    }

    @Test func aNotchWithoutAHousingFloatsBelowTheMenuBar() {
        let notch = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), menuBarHeight: 24, expandedSize: CGSize(width: 360, height: 140))
        expectNoDifference(notch.collapsedFrame(), CGRect(x: 870, y: 1024, width: 180, height: 24))
        expectNoDifference(notch.expandedFrame(), CGRect(x: 780, y: 908, width: 360, height: 140))
    }

    @Test func aHousingOfHalfAPointIsCoveredWhole() {
        let notch = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), notchWidth: 180, notchHeight: 33.5, menuBarHeight: 33.5)
        expectNoDifference(notch.collapsedFrame(), CGRect(x: 666, y: 948, width: 180, height: 34))
    }

    @Test(arguments: [(-14, CGPoint(x: 5, y: 50), false), (0, CGPoint(x: 1, y: 1), true), (18, CGPoint(x: 5, y: 50), true), (18, CGPoint(x: 1, y: 1), false)] as [(CGFloat, CGPoint, Bool)])
    func aNegativeRadiusTakesTheWallsInAndAPositiveOneTheCorners(radius: CGFloat, point: CGPoint, isInside: Bool) {
        expectNoDifference(NotchIslandShape(topCornerRadius: radius, bottomCornerRadius: 20).path(in: CGRect(x: 0, y: 0, width: 320, height: 140)).contains(point), isInside)
    }

    // --- [CHROME]

    @Test(arguments: [(.leftToRight, [4, 8, 12, 0]), (.rightToLeft, [8, 4, 0, 12])] as [(LayoutDirection, [CGFloat])]) func cornersStayOnTheirSideOfTheScreenAndUnstatedOnesFollowThePolicy(
        direction: LayoutDirection, corners: [CGFloat]
    ) {
        let chrome = PanelChromeConfiguration(cornerPolicy: .fixed(12), cornerRadii: SurfaceCornerRadii(topLeft: 4, topRight: 8, bottomRight: -1))
        let radii = chrome.resolvedCornerRadii(in: .system, direction: direction)
        expectNoDifference([radii.topLeading, radii.topTrailing, radii.bottomLeading, radii.bottomTrailing], corners)
    }

    @Test(arguments: [(.regular, false, true), (.regular, true, false), (nil, false, false)] as [(NSGlassEffectView.Style?, Bool, Bool)]) func aPanelDrawsGlassUnlessAPersonOrItsProfileRefusesIt(
        style: NSGlassEffectView.Style?, reducesTransparency: Bool, isGlass: Bool
    ) { expectNoDifference(PanelChromeConfiguration(glassStyle: style).usesNativeGlass(in: .system, reduceTransparency: reducesTransparency), isGlass) }

    @MainActor @Test func aPanelKeepsItsGlassThroughNativeChangesAndItsFocusThroughEverySwitch() throws {
        let window = OffscreenWindow(size: place.size)
        defer { window.close() }
        let content = NSView(frame: CGRect(origin: .zero, size: place.size))
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 100, height: 24))
        content.addSubview(field)
        let shell = PanelShell(chrome: PanelChromeConfiguration(tint: .red), isNative: true, hosting: content)
        window.contentView = shell
        window.orderBack(nil)
        window.makeFirstResponder(field)
        let glass = try #require(shell.glass)
        #expect(glass.tintColor == NSColor(SwiftUI.Color.red))
        let changes: [(style: NSGlassEffectView.Style, isNative: Bool)] = [(.clear, true), (.regular, true), (.regular, false), (.regular, true)]
        let kept = changes.map { style, isNative -> [Bool] in
            shell.apply(PanelChromeConfiguration(glassStyle: style), isNative: isNative)
            return [shell.glass === glass, shell.glass?.tintColor == nil, FocusRestoreStack.unwrapResponder(window.firstResponder) === field]
        }
        expectNoDifference(kept, [[true, true, true], [true, true, true], [false, true, true], [false, true, true]])
    }

    // --- [DRAG]

    @MainActor @Test func aDragHoldsItsPanelOnlyWhileItsSourceAllowsTheDropAndAnswersTheHandlerItBeganWith() {
        let notch = NotchBehavior()
        weak var held: NotchSurfacePin?
        var ends: [String] = []
        let receiver = PanelDropReceiver(
            frame: place,
            holdOpen: {
                let pin = notch.acquirePin()
                held = pin
                return pin
            }, refreshPointer: {})
        func install(_ name: String, performing perform: @escaping @MainActor () -> Void) {
            let handling = PanelDropReceiver.Handling(
                accepts: { _ in .copy }, updates: nil,
                performs: { _ in
                    perform()
                    return true
                }, onEnd: { sequence, isAccepted in ends.append("\(name) \(sequence) \(isAccepted)") })
            receiver.install(handling, for: [.fileURL])
        }
        install("first") { install("second") {} }
        let (refused, accepted) = (SuppliedDrag(sequence: 1), SuppliedDrag(sequence: 2))
        let steps: [(mask: NSDragOperation, receive: @MainActor (any NSDraggingInfo) -> NSDragOperation)] = [
            (.copy, { drag in receiver.draggingEntered(drag) }), (.move, { drag in receiver.draggingUpdated(drag) }), (.copy, { drag in receiver.draggingUpdated(drag) })
        ]
        let shown = steps.map { mask, receive -> [Bool] in
            refused.draggingSourceOperationMask = mask
            return [receive(refused) == .copy, held != nil]
        }
        expectNoDifference(shown, [[true, true], [false, false], [true, true]])
        expectNoDifference(ends, [])
        refused.draggingSourceOperationMask = .move
        #expect(!receiver.performDragOperation(refused))
        #expect(held == nil)
        expectNoDifference(receiver.draggingEntered(accepted), .copy)
        #expect(receiver.performDragOperation(accepted))
        expectNoDifference(ends, ["first 1 false", "first 2 true"])
    }

    // --- [TRANSITION]

    @Test(arguments: [(.system, true, true), (.reduced, false, true), (.disabled, false, false)] as [(Motion.Policy, Bool, Bool)]) func aPanelGrowsOnlyWhereAPersonAllowsMotion(
        policy: Motion.Policy, grows: Bool, fades: Bool
    ) {
        let transition = SurfaceTransitionConfiguration.resolved(for: policy)
        expectNoDifference(transition.sample(phase: .opening, progress: 0).scale < 1, grows)
        expectNoDifference(transition.openDuration > 0, fades)
    }

    @Test(arguments: [(.opening, 0, 1), (.closing, 1, 0)] as [(SurfaceTransitionPhase, Double, Double)]) func aPanelEndsWhereItsTransitionLeads(
        phase: SurfaceTransitionPhase, start: Double, end: Double
    ) {
        let transition = SurfaceTransitionConfiguration.resolved(for: .system)
        expectNoDifference([0, 1].map { transition.sample(phase: phase, progress: $0).opacity }, [start, end])
    }

    // --- [ACTIVITY]

    @Test(
        arguments: [
            (RenderActivityState(), .active), (RenderActivityState(requestedThrottleHz: 30), .throttled(hz: 30)), (RenderActivityState(isWindowOccluded: true), .paused),
            (RenderActivityState(isWindowMiniaturized: true), .paused), (RenderActivityState(session: session(asleep: true)), .paused), (RenderActivityState(session: session(locked: true)), .paused),
            (RenderActivityState(session: session(locked: true), staysAboveLockScreen: true), .active),
            (RenderActivityState(session: session(locked: true, asleep: true), staysAboveLockScreen: true), .paused),
            (RenderActivityState(session: session(onConsole: false), staysAboveLockScreen: true), .paused)
        ] as [(RenderActivityState, RenderActivity)]) func aPanelDrawsWhileSomebodyCanSeeIt(state: RenderActivityState, activity: RenderActivity)
    { expectNoDifference(state.activity, activity) }

    @MainActor @Test func aPanelOnScreenTakesTheRateAndTheLockScreenRuleOfItsNewProfile() {
        var profile = PanelProfile.hud
        (profile.renderThrottleHz, profile.staysAboveLockScreen) = (30, true)
        let gate = RenderActivityMonitor(initialState: RenderActivityState(session: session(locked: true)))
        gate.follow(profile)
        expectNoDifference(gate.activity, .throttled(hz: 30))
    }

    @Test func aPausedTimelineStandsAtItsFirstDate() {
        let start = Date.testEpoch
        let schedule = PausedTimelineSchedule(base: .periodic(from: start, by: 1), isPaused: true)
        expectNoDifference(Array(schedule.entries(from: start, mode: .normal)), [start])
    }

    // --- [PRESENTATION]

    @MainActor struct Presentation {
        @MainActor private final class Screen {
            var shown: [PanelProfile] = []
            var hidden = 0
            var activations = 0
        }

        private let desk = Screen()

        private func panel(_ profile: PanelProfile = .popover, screen: WindowState = .detached) -> SurfacePanel<SwiftUI.Color> {
            let host = PanelHost(
                offscreen: screen,
                activateApplication: { [desk] in
                    desk.activations += 1
                    return nil
                }, present: { [desk] _, profile in desk.shown.append(profile) }, dismiss: { [desk] _ in desk.hidden += 1 })
            return SurfacePanel(profile: profile, host: host, content: { SwiftUI.Color.black })
        }

        @Test func aPanelWithoutAScreenToStandOnStaysClosed() {
            let panel = self.panel()
            panel.show(at: .screen())
            #expect(!panel.isPresented)
            #expect(desk.shown.isEmpty)
        }

        @Test(arguments: [(.launcher, 1), (.popover, 0)] as [(PanelProfile, Int)]) func onlyALauncherActivatesTheAppOffscreen(profile: PanelProfile, activations: Int) {
            let panel = self.panel(profile)
            panel.show(at: .frame(place))
            #expect(panel.isPresented)
            expectNoDifference(panel.frame, place)
            #expect(panel.panelWindow == nil)
            expectNoDifference(desk.shown, [profile])
            expectNoDifference(desk.activations, activations)
        }

        @Test(arguments: [(.popover, 30, true), (.popover, 170, false), (.hud, 30, false)] as [(PanelProfile, CGFloat, Bool)]) func aPanelTakesClicksInItsRegionUnlessItsProfileIgnoresThem(
            profile: PanelProfile, x: CGFloat, takes: Bool
        ) {
            let panel = self.panel()
            panel.setHitRegion { point, bounds in point.x <= bounds.width * 0.5 }
            panel.show(at: .frame(place))
            panel.applyProfile(profile)
            expectNoDifference(panel.contains(CGPoint(x: x, y: 30)), takes)
        }

        @Test(arguments: [(.programmatic, place), (.closed, nil)] as [(DismissReason, CGRect?)]) func aHiddenPanelKeepsItsPlaceAndAClosedOneForgetsIt(reason: DismissReason, frame: CGRect?) {
            let panel = self.panel()
            var reasons: [DismissReason] = []
            panel.onDismiss = { reasons.append($0) }
            panel.show(at: .frame(place))
            panel.dismiss(reason: reason, animated: false)
            #expect(!panel.isPresented)
            expectNoDifference(panel.frame, frame)
            expectNoDifference(reasons, [reason])
            expectNoDifference(desk.hidden, 1)
        }

        @Test func bindingChangesPresentOnceAndStopOpeningAfterDismissal() {
            let panel = self.panel()
            var openings = 0
            panel.onPresented = { openings += 1 }
            panel.onPresentationChanged = { [weak panel] shown in (shown ? panel : nil)?.dismiss(animated: false) }
            panel.prepare(at: .frame(place))
            panel.isPresented = true
            panel.isPresented = false
            #expect(!panel.isPresented)
            #expect(openings == 0)
            #expect(desk.hidden == 1)
            panel.onPresentationChanged = nil
            panel.isPresented = true
            panel.isPresented = true
            #expect(panel.isPresented)
            #expect(desk.shown.count == 2)
        }

        @Test func aPanelClosedWhileItLeavesEndsOnceWithItsFirstReason() {
            let panel = self.panel(screen: WindowState(screenVisibleFrame: CGRect(x: 0, y: 0, width: 500, height: 400)))
            var reasons: [DismissReason] = []
            panel.onDismiss = { reasons.append($0) }
            panel.show(at: .screen(), size: CGSize(width: 100, height: 100))
            panel.onPresentationChanged = { [weak panel] _ in panel?.dismiss(reason: .programmatic, animated: false) }
            panel.dismiss(reason: .outsideClick)
            panel.dismiss(reason: .closed, animated: false)
            expectNoDifference(reasons, [.outsideClick])
            expectNoDifference(desk.hidden, 1)
        }

        @Test func aDismissCallbackCanReplaceOrCancelAPendingOpening() {
            let panel = self.panel()
            panel.show(at: .frame(place))
            panel.onDismiss = { [weak panel] _ in
                panel?.show(at: .frame(place))
                panel?.isPresented = false
            }
            panel.dismiss(animated: false)
            #expect(!panel.isPresented)
            #expect(desk.shown.count == 1)
            #expect(desk.hidden == 1)
        }

        @Test func aCommandOfAPanelRunsOnceThePanelIsGone() {
            let panel = self.panel()
            var hiddenBefore: [Int] = []
            panel.show(at: .frame(place))
            panel.dismiss { hiddenBefore.append(desk.hidden) }
            panel.dismiss(animated: false)
            expectNoDifference(hiddenBefore, [1])
            panel.dismiss { hiddenBefore.append(desk.hidden) }
            expectNoDifference(hiddenBefore, [1, 1])
        }
    }
}
