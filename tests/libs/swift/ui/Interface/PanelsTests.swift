internal import AppKit
internal import CustomDump
internal import Desktop
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [DOUBLES] -------------------------------------------------------------------------

@MainActor private final class BoundSpaceRecorder { var count = 0 }

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite("Windowing Panels") struct PanelsTests {
    @Test func panelArchetypesEncodeDistinctInvariants() {
        let notch = PanelProfile.notch
        #expect(!notch.constrainToVisibleFrame)
        expectNoDifference(notch.level, .popUpMenu)
        #expect(notch.prefersMouseMovedEvents)

        let hud = PanelProfile.hud
        #expect(hud.ignoresMouseEvents)
        #expect(!hud.allowsKeyWindow)
        expectNoDifference(hud.chrome.glassStyle, .clear)

        let launcher = PanelProfile.launcher
        #expect(launcher.activatesApplication)
        #expect(launcher.allowsMainWindow)

        let popover = PanelProfile.popover
        #expect(popover.usesFirstMouse)
        #expect(!popover.activatesApplication)
        #expect(popover.allowsInactiveToolTips)
    }

    @MainActor @Test func surfaceChromeMapsCornerPoliciesAndSkipsGlassWhenDisabled() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let noGlass = SurfaceChrome.makeGlassHost(chrome: PanelChromeConfiguration(glassStyle: nil), contentView: content)
        #expect(noGlass === content)

        let concentric = SurfaceGlassView(chrome: PanelChromeConfiguration(glassStyle: .regular, cornerPolicy: .concentric))
        expectNoDifference(concentric.style, .regular)
        _ = concentric.resolvedCornerConfiguration()

        concentric.perCornerRadii = SurfaceCornerRadii(topLeft: 4, topRight: 4, bottomLeft: 16, bottomRight: 16)
        _ = concentric.resolvedCornerConfiguration()

        let clearInteractive = SurfaceGlassView(chrome: PanelChromeConfiguration(glassStyle: .clear, cornerPolicy: .capsule(maximumRadius: 20), interaction: .interactive), tintColor: .systemBlue)
        expectNoDifference(clearInteractive.style, .clear)
        #expect(clearInteractive.effectIsInteractive)
        expectNoDifference(clearInteractive.tintColor, .systemBlue)

        let tintedHost = SurfaceChrome.makeGlassHost(chrome: PanelChromeConfiguration(glassStyle: .regular), contentView: content, tintColor: .systemGreen) as? SurfaceGlassView
        expectNoDifference(tintedHost?.tintColor, .systemGreen)
    }

    @Test func surfaceTransitionAndPixelAlignmentAreDeterministic() {
        let reduced = SurfaceTransitionConfiguration.resolved(for: .reduced)
        let disabled = SurfaceTransitionConfiguration.resolved(for: .disabled)
        let standard = SurfaceTransitionConfiguration.resolved(for: .system)
        expectNoDifference(reduced.openDuration, MotionScale.reducedDuration)
        expectNoDifference(disabled.openDuration, 0)
        #expect(standard.closedScale < 1)

        let openingStart = SurfaceTransitionMath.interpolate(phase: .opening, progress: 0, configuration: standard)
        let openingEnd = SurfaceTransitionMath.interpolate(phase: .opening, progress: 1, configuration: standard)
        let closingEnd = SurfaceTransitionMath.interpolate(phase: .closing, progress: 1, configuration: standard)
        expectNoDifference(openingStart.opacity, 0)
        expectNoDifference(openingEnd.opacity, 1)
        expectNoDifference(openingEnd.scale, 1)
        expectNoDifference(closingEnd.opacity, 0)

        let aligned = CGRect(x: 10.2, y: 20.7, width: 100.3, height: 50.6).pixelAligned(scale: 2)
        expectNoDifference(aligned.minX, 10)
        expectNoDifference(aligned.minY, 20.5)
        expectNoDifference(aligned.maxX, 110.5)
        expectNoDifference(aligned.maxY, 71.5)
    }

    @MainActor @Test func surfaceSleepGatePausesForLockSleepOcclusionAndFreezesTimeline() {
        let gate = SurfaceSleepGate(initialState: .awake)
        expectNoDifference(gate.activity, .active)
        expectNoDifference(gate.lastPowerAllowanceDiagnostic, nil)

        gate.setThrottleHz(30)
        expectNoDifference(gate.activity, .throttled(hz: 30))

        gate.setSession(.screenLocked)
        expectNoDifference(gate.activity, .paused)

        gate.setSession(.available)
        expectNoDifference(gate.activity, .throttled(hz: 30))

        gate.setSystemSleeping(true)
        expectNoDifference(gate.activity, .paused)

        gate.setSystemSleeping(false)
        gate.setOccluded(true)
        expectNoDifference(gate.activity, .paused)

        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let schedule = PausedTimelineSchedule(base: .periodic(from: origin, by: 1), isPaused: true)
        let entries = Array(schedule.entries(from: origin, mode: .normal))
        expectNoDifference(entries, [origin])

        gate.performTeardown()
    }

    @MainActor @Test func panelPlacementFlipsOverflowingAnchorsAndHonorsNotchBleed() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let bottomEdgeAnchor = CGRect(x: 450, y: 10, width: 100, height: 30)
        let flipped = PanelPlacementResolver.resolveAnchored(
            anchorRect: bottomEdgeAnchor, size: CGSize(width: 200, height: 120), edge: .bottom, margin: 6, flipIfOverflow: true, visibleBounds: visible)
        #expect(flipped.minY >= bottomEdgeAnchor.maxY)

        let notch = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), notchWidth: 180, notchHeight: 38, menuBarHeight: 38, expandedSize: CGSize(width: 420, height: 180))
        #expect(notch.hasHardwareNotch)
        let expanded = notch.expandedFrame(bleed: 4, backingScaleFactor: 2)
        expectNoDifference(expanded.maxY, 982)
        expectNoDifference(expanded.height, 184)
        expectNoDifference(expanded.midX, 756)

        let notchless = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), notchWidth: 0, notchHeight: 0, menuBarHeight: 24, expandedSize: CGSize(width: 360, height: 140))
        #expect(!notchless.hasHardwareNotch)
        expectNoDifference(notchless.menuBarHeight, 24)

        let window = SurfacePanelWindow()
        window.constrainsToVisibleFrame = false
        let unconstrained = NSRect(x: 500, y: 950, width: 420, height: 180)
        let constrainedFrame = window.constrainFrameRect(unconstrained, to: nil)
        expectNoDifference(constrainedFrame, unconstrained)
    }

    @MainActor @Test func notchBehaviorInclusiveMaxYHitTestAndPinRefCounting() {
        let geometry = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), notchWidth: 180, notchHeight: 38, menuBarHeight: 38, expandedSize: CGSize(width: 400, height: 160))
        let behavior = NotchBehavior(expandedSize: CGSize(width: 400, height: 160))
        let collapsed = geometry.collapsedFrame()
        #expect(NotchBehavior.containsInclusiveMaxY(CGPoint(x: collapsed.midX, y: collapsed.maxY), in: collapsed))
        #expect(!NotchBehavior.containsInclusiveMaxY(CGPoint(x: collapsed.midX, y: collapsed.maxY + 0.5), in: collapsed))

        #expect(!behavior.isExpanded)
        expectNoDifference(behavior.transitionGeneration, 0)

        let firstPin = behavior.acquirePin()
        #expect(behavior.isExpanded)
        expectNoDifference(behavior.transitionGeneration, 1)

        let secondPin = behavior.acquirePin()
        #expect(behavior.isExpanded)
        expectNoDifference(behavior.transitionGeneration, 1)

        firstPin.invalidate()
        #expect(behavior.isExpanded)
        expectNoDifference(behavior.transitionGeneration, 1)

        secondPin.invalidate()
        #expect(!behavior.isExpanded)
        expectNoDifference(behavior.transitionGeneration, 2)
    }

    @Test func notchIslandShapeInterpolatesBetweenConcaveAndConvexSmoothly() {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 140)
        let concave = NotchIslandShape(topCornerRadius: -14, bottomCornerRadius: 20)
        let square = NotchIslandShape(topCornerRadius: 0, bottomCornerRadius: 20)
        let convex = NotchIslandShape(topCornerRadius: 18, bottomCornerRadius: 24)

        #expect(!concave.path(in: bounds).isEmpty)
        #expect(!square.path(in: bounds).isEmpty)
        #expect(!convex.path(in: bounds).isEmpty)

        var interpolated = concave
        interpolated.animatableData.interpolate(towards: convex.animatableData, amount: 0.75)
        expectNoDifference(interpolated.topCornerRadius, 10)
        expectNoDifference(interpolated.bottomCornerRadius, 23)
    }

    @MainActor @Test func surfacePanelLifecycleSpaceBinderAndRegionHitTest() {
        let recorder = BoundSpaceRecorder()
        var dismissedReasons: [PanelDismissReason] = []
        var presentedProfiles: [PanelProfile] = []
        var dismissedPanelCount = 0
        var activationCount = 0
        let presenter = SurfacePanelPresenter(
            activateApplication: {
                activationCount += 1
                return nil
            }, present: { _, profile in presentedProfiles.append(profile) }, dismiss: { _ in dismissedPanelCount += 1 })
        let panel = SurfacePanel(
            profile: .popover, transitionConfiguration: .instant, spaceBinder: { _ in recorder.count += 1 }, presenter: presenter,
            content: { Color.black.frame(maxWidth: .infinity, maxHeight: .infinity) })
        panel.onDismiss = { reason in dismissedReasons.append(reason) }
        panel.setHitRegion { point, bounds in point.x >= 0 && point.x <= bounds.width * 0.5 }
        panel.show(at: .frame(CGRect(x: 100, y: 100, width: 200, height: 120)), size: CGSize(width: 200, height: 120))
        #expect(panel.isPresented)
        expectNoDifference(recorder.count, 1)
        expectNoDifference(presentedProfiles.count, 1)
        expectNoDifference(presentedProfiles.first?.allowsKeyWindow, true)
        expectNoDifference(activationCount, 0)
        expectNoDifference(panel.panelWindow?.isVisible, false)
        expectNoDifference(panel.panelWindow?.frame, CGRect(x: 100, y: 100, width: 200, height: 120))
        panel.panelWindow?.contentView?.layoutSubtreeIfNeeded()
        expectNoDifference(panel.panelWindow?.contentView?.hitTest(NSPoint(x: 170, y: 30)), nil)
        #expect(panel.panelWindow?.contentView?.hitTest(NSPoint(x: 30, y: 30)) != nil)

        panel.updateContent(Color.white.frame(maxWidth: .infinity, maxHeight: .infinity))
        panel.applyProfile(PanelProfile.hud)
        #expect(panel.profile.ignoresMouseEvents)

        panel.dismiss(reason: .programmatic, animated: false)
        #expect(!panel.isPresented)
        expectNoDifference(dismissedPanelCount, 1)
        expectNoDifference(dismissedReasons, [.programmatic])
        #expect(panel.sleepGate.state.isWindowOccluded)
        expectNoDifference(panel.sleepGate.activity, .paused)

        panel.show(at: .frame(CGRect(x: 120, y: 120, width: 200, height: 120)), size: CGSize(width: 200, height: 120))
        expectNoDifference(presentedProfiles.count, 2)
        expectNoDifference(presentedProfiles.last?.allowsKeyWindow, false)
        panel.sleepGate.setSession(.available)
        panel.sleepGate.setOccluded(false)
        expectNoDifference(panel.sleepGate.activity, .active)
        panel.dismiss(reason: .closed, animated: false)
        expectNoDifference(dismissedPanelCount, 2)

        var launcherActivatedCount = 0
        let launcherPresenter = SurfacePanelPresenter(activateApplication: {
            launcherActivatedCount += 1
            return nil
        })
        let launcherPanel = SurfacePanel(profile: .launcher, transitionConfiguration: .instant, presenter: launcherPresenter) { Color.black.frame(maxWidth: .infinity, maxHeight: .infinity) }
        launcherPanel.show(at: .frame(CGRect(x: 40, y: 40, width: 240, height: 140)), size: CGSize(width: 240, height: 140))
        expectNoDifference(launcherActivatedCount, 1)
        expectNoDifference(launcherPanel.panelWindow?.isVisible, false)
        launcherPanel.dismiss(reason: .programmatic, animated: false)
    }

    @MainActor @Test func immediateDismissalCompletesAnInFlightPanelDismissalOnce() {
        var dismissals = 0
        var reasons: [PanelDismissReason] = []
        let panel = SurfacePanel(profile: .popover, presenter: SurfacePanelPresenter(dismiss: { _ in dismissals += 1 })) { Color.black.frame(width: 100, height: 100) }
        panel.onDismiss = { reason in reasons.append(reason) }
        panel.show(at: .center(), size: CGSize(width: 100, height: 100))
        panel.dismiss(reason: .outsideClick)
        panel.dismiss(reason: .programmatic, animated: false)

        let dismissedOnce = dismissals == 1
        let outsideClickOnly = reasons == [.outsideClick]
        #expect(!panel.isPresented)
        #expect(dismissedOnce)
        #expect(outsideClickOnly)
    }
}
