import AppKit
import Appearance
import CustomDump
import Effects
import Foundation
internal import Interaction
import MetalPipeline
import Motion
import Testing
internal import WindowControl
import WindowLayout
import WindowServer
import Windowing
import simd

// --- [SUITES] --------------------------------------------------------------------------

@Suite
struct WindowHUDSurfacesTests {
    @Test
    func radialMenuGeometryMatchesRadialStateSectorMathAndClamping() {
        let clamped = RadialMenuOverlayConfiguration(
            size: CGSize(width: 180, height: 180),
            cornerRadius: 80,
            thickness: 6,
            lockRadialMenuToCenter: true,
            hideOnNoSelection: true,
        )
        expectNoDifference(clamped.size, CGSize(width: 180, height: 180))
        expectNoDifference(clamped.cornerRadius, 50)
        expectNoDifference(clamped.thickness, 10)

        let displayBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let centerOrigin = RadialMenuGeometry.resolvedOrigin(
            requested: CGPoint(x: 120, y: 80),
            in: displayBounds,
            configuration: clamped,
        )
        expectNoDifference(centerOrigin, CGPoint(x: 720, y: 450))

        let noSelectionState = RadialState(origin: CGPoint(x: 500, y: 500), slotCount: 8, currentSlot: nil)
        #expect(!RadialMenuGeometry.shouldShow(state: noSelectionState, isCenterSelected: false, configuration: clamped))
        #expect(RadialMenuGeometry.shouldShow(state: noSelectionState, isCenterSelected: true, configuration: clamped))

        let northAxis = RadialMenuGeometry.sectorAxis(forSlot: 0, slotCount: 8)
        let eastAxis = RadialMenuGeometry.sectorAxis(forSlot: 2, slotCount: 8)
        let southAxis = RadialMenuGeometry.sectorAxis(forSlot: 4, slotCount: 8)
        let westAxis = RadialMenuGeometry.sectorAxis(forSlot: 6, slotCount: 8)
        #expect(abs(northAxis.x) < 1e-4 && northAxis.y < -0.999)
        #expect(eastAxis.x > 0.999 && abs(eastAxis.y) < 1e-4)
        #expect(abs(southAxis.x) < 1e-4 && southAxis.y > 0.999)
        #expect(westAxis.x < -0.999 && abs(westAxis.y) < 1e-4)

        let state = RadialState(origin: CGPoint(x: 500, y: 500), slotCount: 8, currentSlot: 2, ringIndex: 1, maxVisitedRing: 2)
        let palette = RadialMenuPalette.from(EffectContext())
        let passInput = RadialMenuGeometry.makePassInput(
            state: state,
            pointer: CGPoint(x: 560, y: 500),
            isCenterSelected: false,
            viewport: HUDOverlayViewport(size: CGSize(width: 180, height: 180), pixelScale: 2),
            palette: palette,
            configuration: clamped,
        )
        #expect(passInput != nil)
        expectNoDifference(passInput?.flags.contains(.hasSelection), true)
        expectNoDifference(passInput?.ringIndex, 1)
        expectNoDifference(passInput?.maxVisitedRing, 2)
    }

    @Test
    @MainActor
    func zonePreviewOverlayEvaluatesCurvesOriginsSpannedSlicesAndCrossDisplaySnap() throws {
        let target = CGRect(x: 400, y: 200, width: 600, height: 400)
        expectNoDifference(
            ZonePreviewGeometry.initialRect(for: target, origin: .cursor(CGPoint(x: 50, y: 60))),
            CGRect(x: 49, y: 59, width: 2, height: 2),
        )
        expectNoDifference(
            ZonePreviewGeometry.initialRect(for: target, origin: .windowFrame(CGRect(x: 10, y: 20, width: 300, height: 200))),
            CGRect(x: 10, y: 20, width: 300, height: 200),
        )
        expectNoDifference(
            ZonePreviewGeometry.initialRect(for: target, origin: .targetCenter),
            CGRect(x: 698, y: 398, width: 4, height: 4),
        )

        let curves: [ZonePreviewCurve] = [
            .instant,
            .linear,
            .easeOut,
            .spring(.snappy),
            .cubicBezier(controlPoint1: CGPoint(x: 0.2, y: 0.9), controlPoint2: CGPoint(x: 0.3, y: 1.0)),
        ]
        for curve in curves {
            let atEnd = curve.evaluate(at: 1)
            let isSettled = abs(atEnd - 1) < 1e-3
            #expect(isSettled, "Curve \(curve) must settle near 1.0")
        }
        expectNoDifference(ZonePreviewCurve.instant.evaluate(at: 0), 1)
        let linearMid = ZonePreviewCurve.linear.evaluate(at: 0.5)
        let isLinearMid = abs(linearMid - 0.5) < 1e-6
        #expect(isLinearMid)

        let sameDisplay = ZonePreviewGeometry.transition(
            previous: ZonePreviewTransitionState(displayID: 1, sourceRect: .zero, targetRect: CGRect(x: 0, y: 0, width: 200, height: 200), snapImmediately: false),
            nextDisplayID: 1,
            targetRect: target,
            origin: .targetCenter,
        )
        #expect(!sameDisplay.snapImmediately)
        expectNoDifference(sameDisplay.sourceRect, CGRect(x: 0, y: 0, width: 200, height: 200))

        let crossDisplay = ZonePreviewGeometry.transition(
            previous: sameDisplay,
            nextDisplayID: 2,
            targetRect: target,
            origin: .targetCenter,
        )
        #expect(crossDisplay.snapImmediately)
        expectNoDifference(crossDisplay.sourceRect, target)

        let leftRect = CGRect(x: 0, y: 0, width: 400, height: 800)
        let midRect = CGRect(x: 416, y: 0, width: 400, height: 800)
        let rightRect = CGRect(x: 832, y: 0, width: 400, height: 800)
        let snapshot = ZonePreviewSnapshot(
            displayID: 1,
            canvasBounds: CGRect(x: 0, y: 0, width: 1232, height: 800),
            zoneRects: [leftRect, midRect, rightRect],
            activeIndices: [0],
            spannedIndices: [0, 1],
        )
        let spannedUnion = ZonePreviewGeometry.combinedTargetRect(
            rects: snapshot.zoneRects,
            spannedIndices: snapshot.spannedIndices,
            activeIndices: snapshot.activeIndices,
        )
        expectNoDifference(spannedUnion, leftRect.union(midRect))

        let passInput = ZonePreviewGeometry.makeZonePassInput(
            snapshot: snapshot,
            interpolatedSingleZoneRect: nil,
            viewport: HUDOverlayViewport(size: snapshot.canvasBounds.size),
            context: EffectContext(),
            configuration: .default,
            reduceMotion: false,
            progress: 1,
        )
        expectNoDifference(passInput.instances.count, 3)
        expectNoDifference(passInput.instances[0].flags.contains(.active), true)
        expectNoDifference(passInput.instances[0].flags.contains(.spanned), true)
        expectNoDifference(passInput.instances[1].flags.contains(.spanned), true)
        expectNoDifference(passInput.instances[2].flags.contains(.spanned), false)

        let previewController = ZonePreviewOverlayController(presenter: .headless)
        let snapPresenter = previewController.makeSnapPresenter(cursorLocation: { CGPoint(x: 120, y: 240) })
        let snapDisplay = EdgeSnapState<CGDirectDisplayID>.DisplayTarget(
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
        )
        let snapState = try #require(
            EdgeSnapState<CGDirectDisplayID>.resolve(
                cursor: CGPoint(x: 1, y: 400),
                on: snapDisplay,
            )
        )
        let handle = snapPresenter(target, snapState)
        #expect(handle != nil)
        #expect(previewController.isVisible)
        handle?.dismiss()
        #expect(!previewController.isVisible)
    }

    @Test
    func focusBorderStrategyAlignmentAndFunctionConstants() {
        let fastRim = OverlaySurfaceCapabilities(hasLayerRim: true, hasCAContext: true)
        let shapeOnly = OverlaySurfaceCapabilities(hasLayerRim: false, hasCAContext: true)
        let shaderOnly = OverlaySurfaceCapabilities(hasLayerRim: false, hasCAContext: false)

        expectNoDifference(
            FocusBorderRenderStrategy.select(
                style: .solid,
                glowRadius: 0,
                preferFastPath: true,
                hasRail: false,
                capabilities: fastRim,
            ),
            .fastLayerRim,
        )
        expectNoDifference(
            FocusBorderRenderStrategy.select(
                style: .solid,
                glowRadius: 0,
                preferFastPath: true,
                hasRail: false,
                capabilities: shapeOnly,
            ),
            .fastShapeLayer,
        )
        expectNoDifference(
            FocusBorderRenderStrategy.select(
                style: .solid,
                glowRadius: 0,
                preferFastPath: true,
                hasRail: false,
                capabilities: shaderOnly,
            ),
            .metalShader(style: .solid, glowEnabled: false),
        )
        expectNoDifference(
            FocusBorderRenderStrategy.select(
                style: .rotatingGradient,
                glowRadius: 10,
                preferFastPath: true,
                hasRail: false,
                capabilities: fastRim,
            ),
            .metalShader(style: .rotatingGradient, glowEnabled: true),
        )
        expectNoDifference(
            FocusBorderRenderStrategy.select(
                style: .ring,
                glowRadius: 0,
                preferFastPath: true,
                hasRail: true,
                capabilities: fastRim,
            ),
            .metalShader(style: .ring, glowEnabled: false),
        )

        let base = CGRect(x: 100, y: 100, width: 500, height: 300)
        expectNoDifference(
            FocusBorderGeometry.outerFrame(for: base, thickness: 4, alignment: .inside, glowRadius: 0),
            base,
        )
        expectNoDifference(
            FocusBorderGeometry.outerFrame(for: base, thickness: 4, alignment: .center, glowRadius: 0),
            base.insetBy(dx: -2, dy: -2),
        )
        expectNoDifference(
            FocusBorderGeometry.outerFrame(for: base, thickness: 4, alignment: .outside, glowRadius: 6),
            base.insetBy(dx: -22, dy: -22),
        )
        expectNoDifference(
            HUDShaderPass.focusBorder(style: .magneticSnap, glowEnabled: true).makeFunctionConstants(),
            FunctionConstants([0: .uint32(FocusBorderStyle.magneticSnap.rawValue), 1: .bool(true)]),
        )
        expectNoDifference(HUDShaderPass.focusBorder(style: nil, glowEnabled: nil).makeFunctionConstants(), nil)
        expectNoDifference(FocusBorderStyle.allCases.count, 13)
    }

    @Test
    func proxyAnimatorProducesZeroTailAndValidTransformsAcrossModes() {
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let dockBounds = CGRect(x: 480, y: 16, width: 40, height: 40)

        for mode in WindowProxyMode.allCases {
            let completed = ProxyAnimationItem(
                id: 42,
                bounds: bounds,
                targetBounds: dockBounds,
                progress: 1.0,
                mode: mode,
                direction: .vanish,
                opacity: 1.0,
            )
            let eval = ProxyTransformGeometry.evaluateWindowServer(completed)
            expectNoDifference(eval.alpha, 0)
            expectNoDifference(eval.shaderProgress, 1)
            expectNoDifference(eval.isCompleted, true)

            let shaderInstance = ProxyTransformGeometry.makeInstanceInput(completed)
            expectNoDifference(shaderInstance.progress, 1)
            expectNoDifference(shaderInstance.opacity, 0)

            let ops = ProxyTransformGeometry.makeTransactionOperations([eval])
            expectNoDifference(ops.count, 2)
        }

        let reducedMotion = ProxyAnimationItem(
            id: 99,
            bounds: bounds,
            targetBounds: dockBounds,
            progress: 0.5,
            mode: .genie,
            reduceMotion: true,
        )
        let evalReduced = ProxyTransformGeometry.evaluateWindowServer(reducedMotion)
        expectNoDifference(evalReduced.transform, CGAffineTransform.identity)
        let isHalfAlpha = abs(evalReduced.alpha - 0.5) < 1e-6
        #expect(isHalfAlpha)
    }

    @Test
    func zoneLayoutEditorSplitsShiftFlipsMergesAndCapturesDesktopSnapshot() {
        let baseLayout = ZoneLayout(name: "Dual", kind: .columns(count: 2, spacing: 16), quickHotkey: 14)
        expectNoDifference(baseLayout.quickHotkey, 9)

        var editor = ZoneEditorModel(layout: baseLayout)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
        expectNoDifference(editor.zoneCount, 2)
        expectNoDifference(editor.resolvedRects(in: bounds).count, 2)

        editor = editor.splittingGridZone(0, fraction: 0.5, axis: .vertical, shiftPressed: false)
        expectNoDifference(editor.zoneCount, 3)
        expectNoDifference(editor.resolvedRects(in: bounds).count, 3)

        editor = editor.splittingGridZone(0, fraction: 0.5, axis: .vertical, shiftPressed: true)
        expectNoDifference(editor.zoneCount, 4)
        expectNoDifference(editor.resolvedRects(in: bounds).count, 4)

        editor = editor.mergingGridZones([0, 3])
        expectNoDifference(editor.zoneCount, 3)
        expectNoDifference(editor.resolvedRects(in: bounds).count, 3)

        editor = editor.withQuickHotkey(3).withSpacing(8, showSpacing: true).withSensitivityRadius(32)
        let saved = editor.toZoneLayout()
        expectNoDifference(saved.quickHotkey, 3)
        expectNoDifference(saved.spacing, 8)
        expectNoDifference(saved.sensitivityRadius, 32)

        var canvasEditor = editor.switchingMode(toCanvas: true, referenceSize: CGSize(width: 1000, height: 600))
        canvasEditor = canvasEditor.addingCanvasZone(CGRect(x: 50, y: 50, width: 300, height: 200))
        expectNoDifference(canvasEditor.zoneCount, 4)
        expectNoDifference(canvasEditor.resolvedRects(in: bounds).count, 4)

        let display = DisplayFrame(
            id: 1,
            bounds: bounds,
            uuid: UUID(),
            usableBounds: bounds,
            scale: 2,
        )
        let capture = DesktopCaptureEditorModel<Int>.capture(
            name: "Dev",
            displays: [display],
            windows: [
                DesktopCaptureCandidate(
                    id: 10,
                    bundleID: "com.apple.Terminal",
                    title: "Terminal",
                    frame: CGRect(x: 20, y: 20, width: 400, height: 500),
                    displayFrame: display,
                )
            ],
            activeLayout: saved,
        )
        let snapshot = capture.snapshot()
        expectNoDifference(snapshot.name, "Dev")
        let capturedApps = snapshot.apps
        expectNoDifference(capturedApps.count, 1)
        expectNoDifference(capturedApps[0].bundleID, "com.apple.Terminal")
        let normalizedWidth = capturedApps[0].normalizedFrame.width
        let isNormalizedWidthValid = normalizedWidth > 0.39 && normalizedWidth < 0.41
        #expect(isNormalizedWidthValid)
    }

    @Test
    @MainActor
    func switcherPanelFiltersOrdersAndDispatchesShortcuts() {
        let profiles = [
            SwitcherProfile(slot: 1, title: "All", filter: .allWindows, order: .recentlyUsed),
            SwitcherProfile(
                slot: 2,
                title: "Active Space",
                filter: SwitcherFilter(activeSpaceOnly: true),
                order: .alphabetical,
            ),
        ]
        let candidates = [
            SwitcherCandidate(id: 1, appBundleID: "com.apple.Safari", appName: "Safari", title: "Docs", spaceID: 10, mruRank: 2),
            SwitcherCandidate(id: 2, appBundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Build Log", spaceID: 10, mruRank: 0),
            SwitcherCandidate(id: 3, appBundleID: "com.apple.Preview", appName: "Preview", title: "Diagram", spaceID: 20, mruRank: 1),
        ]
        let controller = SwitcherPanelController(
            profiles: profiles,
            candidates: candidates,
            activeSpaceID: 10,
        )
        expectNoDifference(controller.state.items.map(\.id), [2, 3, 1])

        controller.query = "Build"
        expectNoDifference(controller.state.items.map(\.id), [2])

        controller.query = ""
        controller.navigate(.next)
        expectNoDifference(controller.selectedID, 3)

        var recordedAction: SwitcherInlineAction?
        var recordedTargetID: Int?
        #expect(
            controller.handleKeyCharacter("M") { action, target in
                recordedAction = action
                recordedTargetID = target.id
            }
        )
        expectNoDifference(recordedAction, .toggleMinimize)
        expectNoDifference(recordedTargetID, 3)

        #expect(controller.handleKeyCharacter("2") { _, _ in })
        expectNoDifference(controller.activeSlot, 2)
        expectNoDifference(controller.state.items.map(\.id), [2, 1])

        controller.update(candidates: [])
        expectNoDifference(controller.selectedID, nil)

        let switcherPanel = controller.makeSurfacePanel(presenter: .headless)
        expectNoDifference(switcherPanel.profile.archetype, .launcher)
    }

    @Test
    @MainActor
    func stripEdgePeekFindsOffscreenColumnsAndCentersOnClick() {
        let columns = [
            StripColumn(members: [101], widthPolicy: .points(value: 700)),
            StripColumn(members: [102], widthPolicy: .points(value: 700)),
            StripColumn(members: [103], widthPolicy: .points(value: 700)),
        ]
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let workspace = StripWorkspace(columns: columns)
            .focusingColumn(0, viewportWidth: 1000, gap: 16)

        let controller = StripEdgePeekController(workspace: workspace, displayFrame: display, gap: 16)
        let indicators = controller.indicators
        #expect(indicators.contains { indicator in indicator.columnIndex == 2 && indicator.side == .trailing })
        for indicator in indicators {
            expectNoDifference(indicator.peekRect.width, 1)
        }

        if let trailing = indicators.first(where: { indicator in indicator.columnIndex == 2 }) {
            let centered = controller.clickToCenter(trailing)
            expectNoDifference(centered.viewport.activeColumnIndex, 2)
            let viewOffset = centered.viewport.viewOffset
            let hasScrolled = viewOffset > 0
            #expect(hasScrolled)
        }
    }

    @Test
    @MainActor
    func integrationAdaptersGateAndCleanUpSafelyWithoutLiveProbes() {
        let panel = ActiveGlassPanel.makePanel(forcesActiveGlassAppearance: true)
        #expect(panel.allowsKeyFocus)

        let zeroSession = LockScreenSpaceSession(connectionID: 0)
        expectNoDifference(zeroSession.spaceID, nil)
        expectNoDifference(zeroSession.ensureSpace(), nil)
        #expect(!zeroSession.destroy())
    }

    @Test
    @MainActor
    func proxyGeometryLocalizesAndYFlipsWhenCanvasBoundsProvided() {
        let item = ProxyAnimationItem(
            id: 42,
            bounds: CGRect(x: 150, y: 800, width: 300, height: 150),
            targetBounds: CGRect(x: 200, y: 250, width: 100, height: 50),
            progress: 0.25,
            mode: .card,
            direction: .vanish,
        )
        let canvas = CGRect(x: 100, y: 200, width: 1000, height: 800)
        let localized = ProxyTransformGeometry.makeInstanceInput(item, in: canvas)
        expectNoDifference(localized.bounds, CGRect(x: 50, y: 50, width: 300, height: 150))
        expectNoDifference(localized.targetBounds, CGRect(x: 100, y: 700, width: 100, height: 50))

        let passthrough = ProxyTransformGeometry.makeInstanceInput(item)
        expectNoDifference(passthrough.bounds, item.bounds)

        let unionRect = ProxyTransformGeometry.boundingRect(for: [item])
        expectNoDifference(unionRect, CGRect(x: 150, y: 250, width: 300, height: 700))

        let controller = ProxyAnimatorController()
        let surfacePanel = controller.makeSurfacePanel(presenter: .headless)
        controller.present(panel: surfacePanel, on: canvas)
        expectNoDifference(controller.canvasBounds, canvas)
        surfacePanel.dismiss(reason: .programmatic, animated: false)
    }

    @Test
    @MainActor
    func stripEdgePeekYFlipsAndContainsHitOnlyNearIndicators() {
        let columns = [
            StripColumn(members: [101], widthPolicy: .points(value: 700)),
            StripColumn(members: [102], widthPolicy: .points(value: 700)),
            StripColumn(members: [103], widthPolicy: .points(value: 700)),
        ]
        let display = CGRect(x: 100, y: 200, width: 1000, height: 800)
        let workspace = StripWorkspace(columns: columns).focusingColumn(0, viewportWidth: 1000, gap: 16)
        let config = StripEdgePeekConfiguration(peekSize: 4, verticalMarginRatio: 0.1)
        let indicators = StripEdgePeekGeometry.indicators(workspace: workspace, displayFrame: display, gap: 16, configuration: config)
        guard let trailing = indicators.first(where: { indicator in indicator.side == .trailing }) else {
            Issue.record("Expected trailing indicator")
            return
        }
        let localRect = StripEdgePeekGeometry.localPeekRect(for: trailing, in: display)
        expectNoDifference(localRect.minX, 996)
        expectNoDifference(localRect.minY, 80)

        #expect(StripEdgePeekGeometry.containsHit(at: CGPoint(x: localRect.midX, y: localRect.midY), indicators: indicators, displayFrame: display))
        #expect(!StripEdgePeekGeometry.containsHit(at: CGPoint(x: 500, y: 400), indicators: indicators, displayFrame: display))
    }

    @Test
    func zoneGridOperationsSplitMergeDividerAndCaptureSelectionStayConsistent() {
        let initialGrid = GridZoneModel(rows: 1, columns: 2, rowsPercents: [1], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 1]])
        let editor = ZoneEditorModel(name: "Split Test", mode: .grid(initialGrid))

        let splitRight = editor.splittingGridZone(1, fraction: 0.5, axis: .vertical)
        if case .grid(let gridAfterVertical) = splitRight.mode {
            expectNoDifference(gridAfterVertical.columns, 3)
            expectNoDifference(gridAfterVertical.cellChildMap, [[0, 1, 2]])
        } else {
            Issue.record("Expected grid mode")
        }

        let splitHorizontal = splitRight.splittingGridZone(1, fraction: 0.5, axis: .horizontal)
        if case .grid(let gridAfterHorizontal) = splitHorizontal.mode {
            expectNoDifference(gridAfterHorizontal.rows, 2)
            expectNoDifference(gridAfterHorizontal.cellChildMap.flatMap(\.self).max(), 3)
        } else {
            Issue.record("Expected grid mode")
        }

        let movedDivider = splitRight.movingGridDivider(axis: .vertical, index: 0, normalizedPosition: 0.25)
        if case .grid(let movedGrid) = movedDivider.mode {
            let delta = abs(movedGrid.columnsPercents[0] - 0.25)
            let tolerance = 0.001
            #expect(delta < tolerance)
        }

        let merged = splitRight.mergingGridZones([1, 2])
        if case .grid(let mergedGrid) = merged.mode {
            expectNoDifference(mergedGrid.cellChildMap, [[0, 1, 1]])
        }

        let displayRect = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let candidate = DesktopCaptureCandidate(
            id: 7,
            bundleID: "com.apple.Safari",
            title: "Safari",
            frame: CGRect(x: 0, y: 0, width: 600, height: 400),
            displayFrame: DisplayFrame(id: 1, bounds: displayRect, uuid: UUID(), usableBounds: displayRect, scale: 2),
        )
        let capture = DesktopCaptureEditorModel<Int>(name: "Work", displays: [], candidates: [candidate])
        expectNoDifference(capture.selectedID, 7)
        expectNoDifference(capture.selecting(nil).selectedID, nil)
    }

    @Test
    @MainActor
    func focusBorderAndRadialControllersHonorHeadlessCapabilitiesAndUpdates() {
        let capabilities = OverlaySurfaceCapabilities(hasLayerRim: false, hasCAContext: false)
        let focusController = FocusBorderOverlayController(
            configuration: FocusBorderConfiguration(style: .rotatingGradient, glowRadius: 8, fadeDuration: 0),
            capabilities: capabilities,
            presenter: .headless,
        )
        focusController.show(target: FocusBorderTarget(frame: CGRect(x: 100, y: 100, width: 400, height: 300)))
        #expect(focusController.isVisible)
        expectNoDifference(focusController.activeStrategy, .metalShader(style: .rotatingGradient, glowEnabled: true))
        focusController.hide(animated: false)
        #expect(!focusController.isVisible)

        let radialController = RadialMenuOverlayController(presenter: .headless)
        radialController.updateConfiguration(
            RadialMenuOverlayConfiguration(size: CGSize(width: 240, height: 240), cornerRadius: 24)
        )
        #expect(!radialController.isVisible)
        let cancelledState = RadialState(origin: CGPoint(x: 300, y: 300), slotCount: 8, currentSlot: 1, cancelled: true)
        radialController.show(
            state: cancelledState,
            pointer: CGPoint(x: 300, y: 300),
            displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
        )
        #expect(!radialController.isVisible)

        let stripController = StripEdgePeekController<Int>(displayFrame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let stripPanel = stripController.makeSurfacePanel(presenter: .headless)
        #expect(!stripPanel.isPresented)
    }
}
