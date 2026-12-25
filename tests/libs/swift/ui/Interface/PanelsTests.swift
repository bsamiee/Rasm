internal import AppKit
internal import CustomDump
internal import Desktop
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct PanelsTests {
    @MainActor @Test func panelPlacementReflectsLogicalEdgesAndConstrainsCursorToTheVisibleDisplay() throws {
        let screen = WindowState(screenVisibleFrame: CGRect(x: -1600, y: 80, width: 1600, height: 920), backingScaleFactor: 2)
        let size = CGSize(width: 300, height: 200)
        func frame(_ placement: PanelPlacement, in direction: LayoutDirection) throws -> CGRect {
            let fit = PanelPlacementResolver.fitting(placement, referenceScreen: nil, direction: direction, constrained: true, offscreen: screen)
            return try #require(fit).frame(size)
        }
        let edge = PanelPlacement.screen(.leading, inset: CGSize(width: 8, height: 0))
        expectNoDifference(try frame(edge, in: .leftToRight), CGRect(x: -1592, y: 440, width: 300, height: 200))
        expectNoDifference(try frame(edge, in: .rightToLeft), CGRect(x: -308, y: 440, width: 300, height: 200))
        expectNoDifference(try frame(.cursor(at: CGPoint(x: -20, y: 120)), in: .rightToLeft), CGRect(x: -300, y: 80, width: 300, height: 200))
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

        let side = CGPoint(x: 5, y: 50)
        let corner = CGPoint(x: 1, y: 1)
        #expect(!concave.path(in: bounds).contains(side))
        #expect(square.path(in: bounds).contains(corner))
        #expect(convex.path(in: bounds).contains(side))
        #expect(!convex.path(in: bounds).contains(corner))

        var interpolated = concave
        interpolated.animatableData.interpolate(towards: convex.animatableData, amount: 0.75)
        expectNoDifference(interpolated.topCornerRadius, 10)
        expectNoDifference(interpolated.bottomCornerRadius, 23)
    }

    @Test func chromeMirrorsPhysicalCornersAndRetainsTheFallbackForUnspecifiedCorners() {
        let chrome = PanelChromeConfiguration(cornerPolicy: .fixed(12), cornerRadii: SurfaceCornerRadii(topLeft: 4, topRight: 8, bottomRight: -1))
        let left = chrome.resolvedCornerRadii(in: .system, direction: .leftToRight)
        let right = chrome.resolvedCornerRadii(in: .system, direction: .rightToLeft)
        expectNoDifference([left.topLeading, left.topTrailing, left.bottomLeading, left.bottomTrailing], [4, 8, 12, 0])
        expectNoDifference([right.topLeading, right.topTrailing, right.bottomLeading, right.bottomTrailing], [8, 4, 0, 12])
        #expect(!chrome.usesNativeGlass(in: .system, reduceTransparency: true))
        let opaque = PanelChromeConfiguration(glassStyle: nil)
        #expect(!opaque.usesNativeGlass(in: .system, reduceTransparency: false))
    }

    @Test func surfaceTransitionAndPixelAlignmentAreDeterministic() {
        let reduced = SurfaceTransitionConfiguration.resolved(for: .reduced)
        let disabled = SurfaceTransitionConfiguration.resolved(for: .disabled)
        let standard = SurfaceTransitionConfiguration.resolved(for: .system)
        expectNoDifference(reduced.openDuration, Motion().reducedDuration)
        expectNoDifference(disabled.openDuration, 0)
        #expect(standard.closedScale < 1)

        let openingStart = standard.sample(phase: .opening, progress: 0)
        let openingEnd = standard.sample(phase: .opening, progress: 1)
        let closingEnd = standard.sample(phase: .closing, progress: 1)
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

    @MainActor @Test func headlessPanelsApplyPlacementRegionAndProfileChangesWithoutCreatingWindows() {
        var dismissedReasons: [DismissReason] = []
        var presentedProfiles: [PanelProfile] = []
        var dismissedPanelCount = 0
        var activationCount = 0
        let presenter = SurfacePanelPresenter(
            offscreen: .detached,
            activateApplication: {
                activationCount += 1
                return nil
            }, present: { _, profile in presentedProfiles.append(profile) }, dismiss: { _ in dismissedPanelCount += 1 })
        let panel = SurfacePanel(profile: .popover, spaceBinder: { _ in Issue.record("A headless panel attempted to bind a window") }, presenter: presenter, content: { Color.black })
        panel.onDismiss = { reason in dismissedReasons.append(reason) }
        panel.setHitRegion { point, bounds in point.x >= 0 && point.x <= bounds.width * 0.5 }
        panel.show(at: .frame(CGRect(x: 100, y: 100, width: 200, height: 120)))
        #expect(panel.isPresented)
        expectNoDifference(panel.panelWindow, nil)
        expectNoDifference(presentedProfiles.first?.allowsKeyWindow, true)
        expectNoDifference(activationCount, 0)
        expectNoDifference(panel.frame, CGRect(x: 100, y: 100, width: 200, height: 120))
        #expect(!panel.contains(CGPoint(x: 170, y: 30)))
        #expect(panel.contains(CGPoint(x: 30, y: 30)))
        panel.updateContent(Color.white)
        panel.applyProfile(PanelProfile.hud)
        #expect(!panel.contains(CGPoint(x: 30, y: 30)))

        panel.dismiss(reason: .programmatic, animated: false)
        #expect(!panel.isPresented)
        expectNoDifference(dismissedPanelCount, 1)
        expectNoDifference(dismissedReasons, [.programmatic])
        #expect(panel.sleepGate.state.isWindowOccluded)
        expectNoDifference(panel.sleepGate.activity, .paused)

        panel.show(at: .screen())
        #expect(!panel.isPresented)
        panel.show(at: .frame(CGRect(x: 120, y: 120, width: 200, height: 120)))
        expectNoDifference(presentedProfiles.count, 2)
        expectNoDifference(presentedProfiles.last?.allowsKeyWindow, false)
        expectNoDifference(panel.frame?.origin, CGPoint(x: 120, y: 120))
        panel.dismiss(reason: .closed, animated: false)
        expectNoDifference(dismissedPanelCount, 2)
        expectNoDifference(panel.frame, nil)

        var launcherActivatedCount = 0
        let launcherPresenter = SurfacePanelPresenter(
            offscreen: .detached,
            activateApplication: {
                launcherActivatedCount += 1
                return nil
            })
        let launcherPanel = SurfacePanel(profile: .launcher, presenter: launcherPresenter) { Color.black }
        launcherPanel.show(at: .frame(CGRect(x: 40, y: 40, width: 240, height: 140)))
        expectNoDifference(launcherActivatedCount, 1)
        expectNoDifference(launcherPanel.panelWindow, nil)
        launcherPanel.dismiss(reason: .closed, animated: false)
    }

    @MainActor @Test func immediateDismissalCompletesAnInFlightPanelDismissalOnce() {
        var dismissals = 0
        var reasons: [DismissReason] = []
        let presenter = SurfacePanelPresenter(offscreen: WindowState(screenVisibleFrame: CGRect(x: 0, y: 0, width: 500, height: 400)), dismiss: { _ in dismissals += 1 })
        let panel = SurfacePanel(profile: .popover, presenter: presenter) { Color.black.frame(width: 100, height: 100) }
        panel.onDismiss = { reason in reasons.append(reason) }
        panel.onPresentationChanged = { [weak panel] presented in
            switch presented {
            case false: panel?.dismiss(reason: .programmatic, animated: false)
            case true: break
            }
        }
        panel.show(at: .screen(), size: CGSize(width: 100, height: 100))
        expectNoDifference(panel.frame, CGRect(x: 200, y: 150, width: 100, height: 100))
        panel.dismiss(reason: .outsideClick)
        panel.dismiss(reason: .closed, animated: false)
        #expect(!panel.isPresented)
        expectNoDifference(dismissals, 1)
        expectNoDifference(reasons, [.outsideClick])
    }
}
