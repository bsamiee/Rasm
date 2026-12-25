internal import AppKit
internal import CustomDump
internal import Desktop
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor private final class Desk {
    let screen: WindowState
    private(set) var shown: [PanelProfile] = []
    private(set) var hidden = 0
    private(set) var activations = 0

    init(screen: WindowState = .detached) { self.screen = screen }

    func panel(_ profile: PanelProfile = .popover) -> SurfacePanel<SwiftUI.Color> {
        let host = PanelHost(
            offscreen: screen,
            activateApplication: {
                self.activations += 1
                return nil
            }, present: { _, profile in self.shown.append(profile) }, dismiss: { _ in self.hidden += 1 })
        return SurfacePanel(profile: profile, host: host, content: { SwiftUI.Color.black })
    }
}

private let place = CGRect(x: 100, y: 100, width: 200, height: 120)

private func session(onConsole: Bool = true, locked: Bool = false, asleep: Bool = false) -> LoginSession { LoginSession(onConsole: onConsole, locked: locked, asleep: asleep) }

// --- [TESTS] ---------------------------------------------------------------------------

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
    expectNoDifference(fitting.frame(CGSize(width: 300, height: 200)), CGRect(origin: origin, size: CGSize(width: 300, height: 200)))
}

@MainActor @Test(arguments: [(.bottom, CGPoint(x: 400, y: 274)), (.top, CGPoint(x: 400, y: 436)), (.leading, CGPoint(x: 244, y: 355)), (.trailing, CGPoint(x: 556, y: 355))] as [(Edge, CGPoint)])
func aPanelStandsBeyondTheSideOfItsControl(edge: Edge, origin: CGPoint) {
    let size = CGSize(width: 200, height: 120)
    let frame = PanelPlacementResolver.resolveAnchored(
        anchorRect: CGRect(x: 450, y: 400, width: 100, height: 30), size: size, edge: edge, margin: 6, flipIfOverflow: true, visibleBounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
    expectNoDifference(frame, CGRect(origin: origin, size: size))
}

@MainActor @Test(arguments: [(true, 46), (false, 0)] as [(Bool, CGFloat)]) func aPanelWithoutRoomBelowItsControlOpensAboveIt(flips: Bool, bottom: CGFloat) {
    let frame = PanelPlacementResolver.resolveAnchored(
        anchorRect: CGRect(x: 450, y: 10, width: 100, height: 30), size: CGSize(width: 200, height: 120), edge: .bottom, margin: 6, flipIfOverflow: flips,
        visibleBounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
    expectNoDifference(frame, CGRect(x: 400, y: bottom, width: 200, height: 120))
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

// --- [TRANSITION]

@Test(arguments: [(.system, true, true), (.reduced, false, true), (.disabled, false, false)] as [(Motion.Policy, Bool, Bool)]) func aPanelGrowsOnlyWhereAPersonAllowsMotion(
    policy: Motion.Policy, grows: Bool, fades: Bool
) {
    let transition = SurfaceTransitionConfiguration.resolved(for: policy)
    expectNoDifference(transition.sample(phase: .opening, progress: 0).scale < 1, grows)
    expectNoDifference(transition.openDuration > 0, fades)
}

@Test(arguments: [(.opening, 0, 1), (.closing, 1, 0)] as [(SurfaceTransitionPhase, Double, Double)]) func aPanelEndsWhereItsTransitionLeads(phase: SurfaceTransitionPhase, start: Double, end: Double) {
    let transition = SurfaceTransitionConfiguration.resolved(for: .system)
    expectNoDifference([0, 1].map { transition.sample(phase: phase, progress: $0).opacity }, [start, end])
}

// --- [ACTIVITY]

@Test(
    arguments: [
        (SurfaceSleepState(), .active), (SurfaceSleepState(requestedThrottleHz: 30), .throttled(hz: 30)), (SurfaceSleepState(isWindowOccluded: true), .paused),
        (SurfaceSleepState(isWindowMiniaturized: true), .paused), (SurfaceSleepState(session: session(asleep: true)), .paused), (SurfaceSleepState(session: session(locked: true)), .paused),
        (SurfaceSleepState(session: session(locked: true), staysAboveLockScreen: true), .active),
        (SurfaceSleepState(session: session(locked: true, asleep: true), staysAboveLockScreen: true), .paused),
        (SurfaceSleepState(session: session(onConsole: false), staysAboveLockScreen: true), .paused)
    ] as [(SurfaceSleepState, RenderActivity)]) func aPanelDrawsWhileSomebodyCanSeeIt(state: SurfaceSleepState, activity: RenderActivity)
{ expectNoDifference(state.activity, activity) }

@MainActor @Test func aPanelOnScreenTakesTheRateAndTheLockScreenRuleOfItsNewProfile() {
    var profile = PanelProfile.hud
    (profile.renderThrottleHz, profile.staysAboveLockScreen) = (30, true)
    let gate = SurfaceSleepGate(initialState: SurfaceSleepState(session: session(locked: true)))
    gate.follow(profile)
    expectNoDifference(gate.activity, .throttled(hz: 30))
}

@Test func aPausedTimelineStandsAtItsFirstDate() {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let schedule = PausedTimelineSchedule(base: .periodic(from: start, by: 1), isPaused: true)
    expectNoDifference(Array(schedule.entries(from: start, mode: .normal)), [start])
}

// --- [PRESENTATION]

@MainActor @Test(.windowGuard) func aPanelShownOffscreenHasAFrameAndNoWindow() {
    let panel = Desk().panel()
    panel.show(at: .frame(place))
    #expect(panel.isPresented)
    expectNoDifference(panel.frame, place)
    expectNoDifference(panel.panelWindow, nil)
}

@MainActor @Test(.windowGuard) func aPanelWithoutAScreenToStandOnStaysClosed() {
    let desk = Desk()
    let panel = desk.panel()
    panel.show(at: .screen())
    #expect(!panel.isPresented)
    expectNoDifference(desk.shown.count, 0)
}

@MainActor @Test(.windowGuard, arguments: [(.launcher, 1), (.popover, 0)] as [(PanelProfile, Int)]) func aLauncherAloneBringsItsAppForward(profile: PanelProfile, activations: Int) {
    let desk = Desk()
    let panel = desk.panel(profile)
    panel.show(at: .frame(place))
    expectNoDifference(desk.activations, activations)
}

@MainActor @Test(.windowGuard, arguments: [(.popover, 30, true), (.popover, 170, false), (.hud, 30, false)] as [(PanelProfile, CGFloat, Bool)])
func aPanelTakesClicksInItsRegionUnlessItsProfileIgnoresThem(profile: PanelProfile, x: CGFloat, takes: Bool) {
    let panel = Desk().panel()
    panel.setHitRegion { point, bounds in point.x <= bounds.width * 0.5 }
    panel.show(at: .frame(place))
    panel.applyProfile(profile)
    expectNoDifference(panel.contains(CGPoint(x: x, y: 30)), takes)
}

@MainActor @Test(.windowGuard, arguments: [(.programmatic, place), (.closed, nil)] as [(DismissReason, CGRect?)]) func aHiddenPanelKeepsItsPlaceAndAClosedOneForgetsIt(
    reason: DismissReason, frame: CGRect?
) {
    let desk = Desk()
    let panel = desk.panel()
    var reasons: [DismissReason] = []
    panel.onDismiss = { reasons.append($0) }
    panel.show(at: .frame(place))
    panel.dismiss(reason: reason, animated: false)
    #expect(!panel.isPresented)
    expectNoDifference(panel.frame, frame)
    expectNoDifference(reasons, [reason])
    expectNoDifference(desk.hidden, 1)
}

@MainActor @Test(.windowGuard) func aPanelClosedWhileItLeavesEndsOnceWithItsFirstReason() {
    let desk = Desk(screen: WindowState(screenVisibleFrame: CGRect(x: 0, y: 0, width: 500, height: 400)))
    let panel = desk.panel()
    var reasons: [DismissReason] = []
    panel.onDismiss = { reasons.append($0) }
    panel.onPresentationChanged = { [weak panel] isPresented in
        switch isPresented {
        case false: panel?.dismiss(reason: .programmatic, animated: false)
        case true: break
        }
    }
    panel.show(at: .screen(), size: CGSize(width: 100, height: 100))
    panel.dismiss(reason: .outsideClick)
    panel.dismiss(reason: .closed, animated: false)
    expectNoDifference(reasons, [.outsideClick])
    expectNoDifference(desk.hidden, 1)
}

@MainActor @Test(.windowGuard) func aCommandOfAPanelRunsOnceThePanelIsGone() {
    let desk = Desk()
    let panel = desk.panel()
    var hiddenBefore: [Int] = []
    panel.show(at: .frame(place))
    panel.dismiss { hiddenBefore.append(desk.hidden) }
    panel.dismiss(animated: false)
    expectNoDifference(hiddenBefore, [1])
    panel.dismiss { hiddenBefore.append(desk.hidden) }
    expectNoDifference(hiddenBefore, [1, 1])
}
