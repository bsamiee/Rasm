internal import AppKit
internal import Motion
internal import SwiftUI
internal import Testing
@testable import Windowing

@MainActor
private final class BoundSpaceRecorder {
    var count = 0
}

@Suite("Windowing Panels")
struct PanelsTests {
    // --- [OPERATIONS] ------------------------------------------------------------------

    @Test
    func panelArchetypesEncodeDistinctInvariants() {
        let notch = PanelArchetype.notch.profile
        #expect(!notch.constrainToVisibleFrame)
        let notchLevelIsPopUp = notch.level == .popUpMenu
        #expect(notchLevelIsPopUp)
        #expect(notch.prefersMouseMovedEvents)

        let hud = PanelArchetype.hud.profile
        #expect(hud.ignoresMouseEvents)
        #expect(!hud.allowsKeyWindow)
        let hudClearGlass = hud.chrome.glassStyle == .clear
        #expect(hudClearGlass)

        let launcher = PanelArchetype.launcher.profile
        #expect(launcher.activatesApplication)
        #expect(launcher.allowsMainWindow)

        let popover = PanelArchetype.popover.profile
        #expect(popover.usesFirstMouse)
        #expect(!popover.activatesApplication)
        #expect(popover.allowsInactiveToolTips)
    }

    @MainActor
    @Test
    func surfaceChromeMapsCornerPoliciesAndSkipsGlassWhenDisabled() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let noGlass = SurfaceChrome.makeGlassHost(
            chrome: PanelChromeConfiguration(glassStyle: nil),
            contentView: content,
        )
        let isSameView = noGlass === content
        #expect(isSameView)

        let concentric = SurfaceGlassView(chrome: PanelChromeConfiguration(glassStyle: .regular, cornerPolicy: .concentric))
        let isRegular = concentric.style == .regular
        #expect(isRegular)
        _ = concentric.resolvedCornerConfiguration()

        concentric.perCornerRadii = SurfaceCornerRadii(topLeft: 4, topRight: 4, bottomLeft: 16, bottomRight: 16)
        _ = concentric.resolvedCornerConfiguration()

        let clearInteractive = SurfaceGlassView(
            chrome: PanelChromeConfiguration(glassStyle: .clear, cornerPolicy: .capsule(maximumRadius: 20), isInteractiveGlass: true),
            tintColor: .systemBlue,
        )
        let isClear = clearInteractive.style == .clear
        #expect(isClear)
        #expect(clearInteractive.effectIsInteractive)
        let isBlueTint = clearInteractive.tintColor == .systemBlue
        #expect(isBlueTint)

        let tintedHost =
            SurfaceChrome.makeGlassHost(
                chrome: PanelChromeConfiguration(glassStyle: .regular),
                contentView: content,
                tintColor: .systemGreen,
            ) as? SurfaceGlassView
        let isGreenTint = tintedHost?.tintColor == .systemGreen
        #expect(isGreenTint)
    }

    @Test
    func surfaceTransitionAndPixelAlignmentAreDeterministic() {
        let reduced = SurfaceTransitionConfiguration.resolved(for: .reduced)
        let disabled = SurfaceTransitionConfiguration.resolved(for: .disabled)
        let standard = SurfaceTransitionConfiguration.resolved(for: .system)
        let reducedMatchesScale = reduced.openDuration == MotionScale.reducedDuration
        let disabledDurationZero = disabled.openDuration == 0
        let standardShrinksOnClose = standard.closedScale < 1
        #expect(reducedMatchesScale)
        #expect(disabledDurationZero)
        #expect(standardShrinksOnClose)

        let openingStart = SurfaceTransitionMath.interpolate(phase: .opening, progress: 0, configuration: standard)
        let openingEnd = SurfaceTransitionMath.interpolate(phase: .opening, progress: 1, configuration: standard)
        let closingEnd = SurfaceTransitionMath.interpolate(phase: .closing, progress: 1, configuration: standard)
        let openingStartsClear = openingStart.opacity == 0
        let openingEndsOpaque = openingEnd.opacity == 1
        let openingEndsUnitScale = openingEnd.scale == 1
        let closingEndsClear = closingEnd.opacity == 0
        #expect(openingStartsClear)
        #expect(openingEndsOpaque)
        #expect(openingEndsUnitScale)
        #expect(closingEndsClear)

        let aligned = CGRect(x: 10.2, y: 20.7, width: 100.3, height: 50.6).pixelAligned(scale: 2)
        let alignedMinX = aligned.minX == 10
        let alignedMinY = aligned.minY == 20.5
        let alignedMaxX = aligned.maxX == 110.5
        let alignedMaxY = aligned.maxY == 71.5
        #expect(alignedMinX)
        #expect(alignedMinY)
        #expect(alignedMaxX)
        #expect(alignedMaxY)
    }

    @MainActor
    @Test
    func surfaceSleepGatePausesForLockSleepOcclusionAndFreezesTimeline() {
        let gate = SurfaceSleepGate(initialState: .awake)
        let initialActive = gate.activity == .active
        let noFailure = gate.lastPowerAllowanceDiagnostic == nil
        #expect(initialActive)
        #expect(noFailure)

        gate.setThrottleHz(30)
        let throttled30 = gate.activity == .throttled(hz: 30)
        #expect(throttled30)

        gate.setSession(.screenLocked)
        let pausedOnLock = gate.activity == .paused
        #expect(pausedOnLock)

        gate.setSession(.available)
        let restored30 = gate.activity == .throttled(hz: 30)
        #expect(restored30)

        gate.setSystemSleeping(true)
        let pausedOnSleep = gate.activity == .paused
        #expect(pausedOnSleep)

        gate.setSystemSleeping(false)
        gate.setOccluded(true)
        let pausedOnOcclusion = gate.activity == .paused
        #expect(pausedOnOcclusion)

        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let schedule = PausedTimelineSchedule(base: .periodic(from: origin, by: 1), isPaused: true)
        let entries = Array(schedule.entries(from: origin, mode: .normal))
        let frozenToOrigin = entries == [origin]
        #expect(frozenToOrigin)

        gate.performTeardown()
    }

    @MainActor
    @Test
    func panelPlacementFlipsOverflowingAnchorsAndHonorsNotchBleed() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let bottomEdgeAnchor = CGRect(x: 450, y: 10, width: 100, height: 30)
        let flipped = PanelPlacementResolver.resolveAnchored(
            anchorRect: bottomEdgeAnchor,
            size: CGSize(width: 200, height: 120),
            edge: .bottom,
            margin: 6,
            flipIfOverflow: true,
            visibleBounds: visible,
        )
        let flippedAboveAnchor = flipped.minY >= bottomEdgeAnchor.maxY
        #expect(flippedAboveAnchor)

        let notch = NotchGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            notchWidth: 180,
            notchHeight: 38,
            menuBarHeight: 38,
            expandedSize: CGSize(width: 420, height: 180),
        )
        #expect(notch.hasHardwareNotch)
        let expanded = notch.expandedFrame(bleed: 4, backingScaleFactor: 2)
        let expandedMaxYMatches = expanded.maxY == 982
        let expandedHeightMatches = expanded.height == 184
        let expandedMidXMatches = expanded.midX == 756
        #expect(expandedMaxYMatches)
        #expect(expandedHeightMatches)
        #expect(expandedMidXMatches)

        let notchless = NotchGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            notchWidth: 0,
            notchHeight: 0,
            menuBarHeight: 24,
            expandedSize: CGSize(width: 360, height: 140),
        )
        #expect(!notchless.hasHardwareNotch)
        let notchlessMenuBar = notchless.menuBarHeight == 24
        #expect(notchlessMenuBar)

        let window = SurfacePanelWindow()
        window.constrainsToVisibleFrame = false
        let unconstrained = NSRect(x: 500, y: 950, width: 420, height: 180)
        let constrainedFrame = window.constrainFrameRect(unconstrained, to: nil)
        let preservedUnconstrained = constrainedFrame == unconstrained
        #expect(preservedUnconstrained)
    }

    @MainActor
    @Test
    func notchBehaviorInclusiveMaxYHitTestAndPinRefCounting() {
        let geometry = NotchGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            notchWidth: 180,
            notchHeight: 38,
            menuBarHeight: 38,
            expandedSize: CGSize(width: 400, height: 160),
        )
        let behavior = NotchBehavior(expandedSize: CGSize(width: 400, height: 160))
        let collapsed = geometry.collapsedFrame()
        #expect(NotchBehavior.containsInclusiveMaxY(CGPoint(x: collapsed.midX, y: collapsed.maxY), in: collapsed))
        #expect(!NotchBehavior.containsInclusiveMaxY(CGPoint(x: collapsed.midX, y: collapsed.maxY + 0.5), in: collapsed))

        #expect(!behavior.isExpanded)
        let genZero = behavior.transitionGeneration == 0
        #expect(genZero)

        let firstPin = behavior.acquirePin()
        #expect(behavior.isExpanded)
        let genOneFirst = behavior.transitionGeneration == 1
        #expect(genOneFirst)

        let secondPin = behavior.acquirePin()
        #expect(behavior.isExpanded)
        let genOneSecond = behavior.transitionGeneration == 1
        #expect(genOneSecond)

        firstPin.invalidate()
        #expect(behavior.isExpanded)
        let genStillOne = behavior.transitionGeneration == 1
        #expect(genStillOne)

        secondPin.invalidate()
        #expect(!behavior.isExpanded)
        let genTwo = behavior.transitionGeneration == 2
        #expect(genTwo)
    }

    @Test
    func notchIslandShapeInterpolatesBetweenConcaveAndConvexSmoothly() {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 140)
        let concave = NotchIslandShape(topCornerRadius: -14, bottomCornerRadius: 20)
        let square = NotchIslandShape(topCornerRadius: 0, bottomCornerRadius: 20)
        let convex = NotchIslandShape(topCornerRadius: 18, bottomCornerRadius: 20)

        #expect(!concave.path(in: bounds).isEmpty)
        #expect(!square.path(in: bounds).isEmpty)
        #expect(!convex.path(in: bounds).isEmpty)

        var interpolated = concave
        interpolated.animatableData = AnimatableValues(10, 22)
        let topRadiusUpdated = interpolated.topCornerRadius == 10
        let bottomRadiusUpdated = interpolated.bottomCornerRadius == 22
        #expect(topRadiusUpdated)
        #expect(bottomRadiusUpdated)
    }

    @Test
    func arrangementNormalizationAndSnapCoordinateTranslation() {
        let item = WindowArrangementItem(
            id: 7,
            title: "Editor",
            frame: CGRect(x: 200, y: 100, width: 400, height: 300),
        )
        let norm = item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600))
        let normMinXMatches = abs(norm.minX - 0.25) < 0.001
        let normWidthMatches = abs(norm.width - 0.5) < 0.001
        #expect(normMinXMatches)
        #expect(normWidthMatches)

        let moved = WindowSnapCoordinateMath.appKitOrigin(
            initialOrigin: CGPoint(x: 100, y: 500),
            quartzTranslation: CGSize(width: 40, height: -25),
        )
        let originMatches = moved == CGPoint(x: 140, y: 525)
        #expect(originMatches)
    }

    @MainActor
    @Test
    func surfacePanelLifecycleSpaceBinderAndRegionHitTest() {
        let recorder = BoundSpaceRecorder()
        var dismissedReasons: [PanelDismissReason] = []
        var presentedProfiles: [PanelProfile] = []
        var dismissedPanelCount = 0
        var activationCount = 0
        let presenter = SurfacePanelPresenter(
            activateApplication: {
                activationCount += 1
                return nil
            },
            present: { _, profile in
                presentedProfiles.append(profile)
            },
            dismiss: { _ in
                dismissedPanelCount += 1
            },
        )
        let panel = SurfacePanel(
            archetype: .popover,
            transitionConfiguration: .instant,
            spaceBinder: { _ in recorder.count += 1 },
            presenter: presenter,
        ) {
            Color.black.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        panel.onDismiss = { reason in dismissedReasons.append(reason) }
        panel.setHitRegion { point, bounds in
            point.x >= 0 && point.x <= bounds.width * 0.5
        }
        panel.show(at: .frame(CGRect(x: 100, y: 100, width: 200, height: 120)), size: CGSize(width: 200, height: 120))
        #expect(panel.isPresented)
        let boundOnce = recorder.count == 1
        let presentedOnce = presentedProfiles.count == 1
        let presentedKeyCapable = presentedProfiles.first?.allowsKeyWindow == true
        let noLiveActivation = activationCount == 0
        let staysOffScreen = panel.panelWindow?.isVisible == false
        let frameApplied = panel.panelWindow?.frame == CGRect(x: 100, y: 100, width: 200, height: 120)
        #expect(boundOnce)
        #expect(presentedOnce)
        #expect(presentedKeyCapable)
        #expect(noLiveActivation)
        #expect(staysOffScreen)
        #expect(frameApplied)
        panel.panelWindow?.contentView?.layoutSubtreeIfNeeded()
        let missHitTest = panel.panelWindow?.contentView?.hitTest(NSPoint(x: 170, y: 30)) == nil
        let hitHitTest = panel.panelWindow?.contentView?.hitTest(NSPoint(x: 30, y: 30)) != nil
        #expect(missHitTest)
        #expect(hitHitTest)

        panel.updateContent(Color.white.frame(maxWidth: .infinity, maxHeight: .infinity))
        panel.applyProfile(PanelArchetype.hud.profile)
        #expect(panel.profile.ignoresMouseEvents)

        panel.dismiss(reason: .programmatic, animated: false)
        #expect(!panel.isPresented)
        let dismissedPanelOnce = dismissedPanelCount == 1
        let dismissedProgrammatic = dismissedReasons == [.programmatic]
        let occludedOnDismiss = panel.sleepGate.state.isWindowOccluded
        let pausedOnDismiss = panel.sleepGate.activity == .paused
        #expect(dismissedPanelOnce)
        #expect(dismissedProgrammatic)
        #expect(occludedOnDismiss)
        #expect(pausedOnDismiss)

        panel.show(at: .frame(CGRect(x: 120, y: 120, width: 200, height: 120)), size: CGSize(width: 200, height: 120))
        let presentedTwice = presentedProfiles.count == 2
        let reshownNonKey = presentedProfiles.last?.allowsKeyWindow == false
        #expect(presentedTwice)
        #expect(reshownNonKey)
        panel.sleepGate.setSession(.available)
        panel.sleepGate.setOccluded(false)
        let activeAfterReshow = panel.sleepGate.activity == .active
        #expect(activeAfterReshow)
        panel.dismiss(reason: .closed, animated: false)
        let dismissedPanelTwice = dismissedPanelCount == 2
        #expect(dismissedPanelTwice)

        var launcherActivatedCount = 0
        let launcherPresenter = SurfacePanelPresenter(
            activateApplication: {
                launcherActivatedCount += 1
                return nil
            }
        )
        let launcherPanel = SurfacePanel(
            archetype: .launcher,
            transitionConfiguration: .instant,
            presenter: launcherPresenter,
        ) {
            Color.black.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        launcherPanel.show(at: .frame(CGRect(x: 40, y: 40, width: 240, height: 140)), size: CGSize(width: 240, height: 140))
        let launcherActivatedOnce = launcherActivatedCount == 1
        let launcherStaysOffScreen = launcherPanel.panelWindow?.isVisible == false
        #expect(launcherActivatedOnce)
        #expect(launcherStaysOffScreen)
        launcherPanel.dismiss(reason: .programmatic, animated: false)
    }

    @MainActor
    @Test
    func immediateDismissalCompletesAnInFlightPanelDismissalOnce() {
        var dismissals = 0
        var reasons: [PanelDismissReason] = []
        let panel = SurfacePanel(
            archetype: .popover,
            presenter: SurfacePanelPresenter(dismiss: { _ in dismissals += 1 }),
        ) {
            Color.black.frame(width: 100, height: 100)
        }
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
