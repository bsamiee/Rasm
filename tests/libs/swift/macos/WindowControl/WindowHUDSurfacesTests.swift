import AppKit
internal import CasePathsCore
import CustomDump
import Desktop
import Effects
import Foundation
import Interface
internal import OverlayLayout
import Rendering
import SwiftUI
internal import Tagged
import Testing
import WindowServer
import simd

@testable internal import WindowControl

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ZoneEditorMode {
    fileprivate var grid: GridZoneModel? {
        switch self {
        case .grid(let grid): grid
        case .canvas: nil
        }
    }
}

// --- [SUITES] --------------------------------------------------------------------------

@Suite struct WindowHUDSurfacesTests {
    @Test func arrangementNormalizationAndSnapCoordinateTranslation() {
        let item = WindowArrangementItem(id: 7, title: "Editor", frame: CGRect(x: 200, y: 100, width: 400, height: 300))
        let norm = item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600))
        let normMinXMatches = abs(norm.minX - 0.25) < 0.001
        let normWidthMatches = abs(norm.width - 0.5) < 0.001
        #expect(normMinXMatches)
        #expect(normWidthMatches)

        let moved = WindowSnapCoordinateMath.appKitOrigin(initialOrigin: CGPoint(x: 100, y: 500), quartzTranslation: CGSize(width: 40, height: -25))
        let originMatches = moved == CGPoint(x: 140, y: 525)
        #expect(originMatches)
    }

    @Test func radialMenuPassInputMatchesRadialStateSectorMathAndAuthoredGeometry() {
        let clamped = RadialMenuConfiguration(size: CGSize(width: 180, height: 180), cornerRadius: 80, thickness: 6).clamped
        expectNoDifference(clamped.size, CGSize(width: 180, height: 180))
        expectNoDifference(clamped.cornerRadius, 80)
        expectNoDifference(clamped.thickness, 6)

        let viewport = HUDOverlayViewport(size: clamped.canvasSize(for: .standard, pixelScale: 2), pixelScale: 2)
        let axes = [0, 2, 4, 6].map { slot in
            RadialState(origin: .zero, slotCount: 8, currentSlot: slot).uniforms(
                metrics: .standard, selected: true, configuration: clamped, viewport: viewport, context: EffectContext(), entry: 1, time: 0
            ).sectorAxis
        }
        #expect(abs(axes[0].x) < 1e-4 && axes[0].y < -0.999)
        #expect(axes[1].x > 0.999 && abs(axes[1].y) < 1e-4)
        #expect(abs(axes[2].x) < 1e-4 && axes[2].y > 0.999)
        #expect(axes[3].x < -0.999 && abs(axes[3].y) < 1e-4)

        let state = RadialState(origin: CGPoint(x: 500, y: 500), slotCount: 8, currentSlot: 2, ringIndex: 1, maxVisitedRing: 2)
        let uniforms = state.uniforms(metrics: .standard, selected: true, configuration: clamped, viewport: viewport, context: EffectContext(), entry: 1, time: 0)
        expectNoDifference(uniforms.flags.contains(.hasSelection), true)
        expectNoDifference(uniforms.outerRadius, Float(RadialMetrics.standard.outerRadius))
        expectNoDifference(uniforms.innerRadius, uniforms.outerRadius - Float(clamped.thickness))
        expectNoDifference(uniforms.commitRadius, Float(RadialMetrics.standard.commitRadius))
        expectNoDifference(uniforms.ringOrigin, Float(RadialMetrics.standard.innerRadius))
        expectNoDifference(uniforms.ringIndex, 1)
        expectNoDifference(uniforms.maxVisitedRing, 2)
    }

    @Test @MainActor func zonePreviewResolvesOriginsSpannedTargetAndSnapPresenterVisibility() throws {
        let target = CGRect(x: 400, y: 200, width: 600, height: 400)
        expectNoDifference(ZonePreviewOrigin.cursor(CGPoint(x: 50, y: 60)).frame(for: target, cursor: nil), CGRect(x: 49, y: 59, width: 2, height: 2))
        expectNoDifference(ZonePreviewOrigin.cursor().frame(for: target, cursor: CGPoint(x: 10, y: 10)), CGRect(x: 9, y: 9, width: 2, height: 2))
        expectNoDifference(ZonePreviewOrigin.windowFrame(CGRect(x: 10, y: 20, width: 300, height: 200)).frame(for: target, cursor: nil), CGRect(x: 10, y: 20, width: 300, height: 200))
        expectNoDifference(ZonePreviewOrigin.targetCenter.frame(for: target, cursor: nil), CGRect(x: 698, y: 398, width: 4, height: 4))

        let zones = [CGRect(x: 0, y: 0, width: 400, height: 800), CGRect(x: 416, y: 0, width: 400, height: 800), CGRect(x: 832, y: 0, width: 400, height: 800)]
        let canvas = CGRect(x: 0, y: 0, width: 1232, height: 800)
        expectNoDifference(ZonePreviewSnapshot(displayID: 1, canvasBounds: canvas, zoneRects: zones, activeIndices: [0], spannedIndices: [0, 1]).target, zones[0].union(zones[1]))
        expectNoDifference(ZonePreviewSnapshot(displayID: 1, canvasBounds: canvas, zoneRects: zones, activeIndices: [2]).target, zones[2])
        expectNoDifference(ZonePreviewSnapshot(displayID: 1, canvasBounds: canvas, zoneRects: [], activeIndices: [5]).target, canvas)

        let previewController = ZonePreviewOverlayController(presenter: .headless)
        let snapPresenter = previewController.makeSnapPresenter(cursorLocation: { CGPoint(x: 120, y: 240) })
        let snapState = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 400), on: DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800))))
        let handle = snapPresenter(target, snapState)
        #expect(previewController.isVisible)
        handle?.dismiss()
        #expect(!previewController.isVisible)
    }

    @Test func focusBorderStrategyAlignmentAndFunctionConstants() {
        expectNoDifference(FocusBorderConfiguration(alignment: .inside, thickness: 4).margin, 0)
        expectNoDifference(FocusBorderConfiguration(alignment: .center, thickness: 4).margin, 2)
        expectNoDifference(FocusBorderConfiguration(alignment: .outside, thickness: 4, glowRadius: 6).margin, 22)
        expectNoDifference(HUDShaderPass.focusBorder(style: .magneticSnap, glowEnabled: true).functionConstants, FunctionConstants([0: .uint32(12), 1: .bool(true)]))
        expectNoDifference(HUDShaderPass.focusBorder(style: nil, glowEnabled: nil).functionConstants, [:])
        expectNoDifference(FocusBorderStyle.allCases.count, 13)
    }

    @Test func proxyAnimatorProducesZeroTailAndValidTransformsAcrossModes() {
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let dockBounds = CGRect(x: 480, y: 16, width: 40, height: 40)

        WindowProxyMode.allCases.forEach { mode in
            let completed = ProxyAnimationItem(id: 42, proxy: WindowProxyInstanceInput(bounds: bounds, targetBounds: dockBounds, progress: 1.0, opacity: 1.0), mode: mode, direction: .vanish)
            expectNoDifference(completed.alpha, 0)
            expectNoDifference(completed.shaderProgress, 1)

            let shaderInstance = completed.instance(in: bounds)
            expectNoDifference(shaderInstance.progress, 1)
            expectNoDifference(shaderInstance.opacity, 0)
            expectNoDifference(completed.operations.count, 2)
        }

        let reducedMotion = ProxyAnimationItem(
            id: 99, proxy: WindowProxyInstanceInput(bounds: bounds, targetBounds: dockBounds, progress: 0.5, flags: [.continuousCorners, .reduceMotion]), mode: .genie)
        expectNoDifference(reducedMotion.transform, CGAffineTransform.identity)
        let isHalfAlpha = abs(reducedMotion.alpha - 0.5) < 1e-6
        #expect(isHalfAlpha)
    }

    @Test func zoneLayoutEditorSplitsShiftFlipsMergesAndCapturesDesktopSnapshot() {
        let baseLayout = ZoneLayout(name: "Dual", kind: .columns(count: 2), quickHotkey: 14)
        expectNoDifference(baseLayout.quickHotkey, 9)

        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
        var editor = ZoneEditorModel(layout: baseLayout, referenceSize: bounds.size)
        expectNoDifference(editor.layout.resolvedZoneRects(in: bounds).count, 2)

        editor = editor.applying(.split(0, along: .horizontal))
        expectNoDifference(editor.layout.resolvedZoneRects(in: bounds).count, 3)

        editor = editor.applying(.split(0, along: .vertical))
        expectNoDifference(editor.layout.resolvedZoneRects(in: bounds).count, 4)

        editor = editor.applying(.merge([0, 3]))
        expectNoDifference(editor.layout.resolvedZoneRects(in: bounds).count, 3)

        (editor.quickHotkey, editor.spacing, editor.sensitivityRadius) = (3, 8, 32)
        let saved = editor.layout
        expectNoDifference(saved.quickHotkey, 3)
        expectNoDifference(saved.spacing, 8)
        expectNoDifference(saved.sensitivityRadius, 32)

        let canvasEditor = editor.applying(.convert(to: .canvas)).applying(.add(CGRect(x: 50, y: 50, width: 300, height: 200)))
        expectNoDifference(canvasEditor.layout.resolvedZoneRects(in: bounds).count, 4)

        let display = DisplayFrame(id: 1, bounds: bounds, uuid: UUID(), usableBounds: bounds, scale: 2)
        let capture = DesktopCaptureEditorModel<Int>(
            name: "Dev", displays: [display],
            windows: [DesktopCaptureCandidate(id: 10, bundleID: "com.apple.Terminal", title: "Terminal", frame: CGRect(x: 20, y: 20, width: 400, height: 500), displayFrame: display)],
            activeLayout: saved)
        let snapshot = capture.snapshot
        expectNoDifference(snapshot.name, "Dev")
        let capturedApps = snapshot.apps
        expectNoDifference(capturedApps.count, 1)
        expectNoDifference(capturedApps[0].bundleID, "com.apple.Terminal")
        let normalizedWidth = capturedApps[0].normalizedFrame.width
        let isNormalizedWidthValid = normalizedWidth > 0.39 && normalizedWidth < 0.41
        #expect(isNormalizedWidthValid)
    }

    @Test func switcherPanelFiltersOrdersAndDispatchesShortcuts() throws {
        let profiles = [SwitcherProfile(slot: 1, title: "All"), SwitcherProfile(slot: 2, title: "Active Space", filter: SwitcherFilter(conditions: [.activeSpace]), order: .alphabetical)]
        let windows = [
            DesktopFixtures.makeWindow(id: 1, pid: 101, bundleID: "com.apple.Safari", appName: "Safari", title: "Docs", mruRank: 2),
            DesktopFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Build Log", mruRank: 0),
            DesktopFixtures.makeWindow(id: 3, pid: 103, bundleID: "com.apple.Preview", appName: "Preview", title: "Diagram", spaceID: 20, mruRank: 1)
        ]
        var policy = DesktopPolicy.standard
        policy.switcherProfiles = profiles
        var state = DesktopFixtures.makeState(windows: windows, focusedWindowID: 2, policy: policy)

        _ = state.reduce(.execute(command: .switcherOpen(slot: 1)))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2), .window(3), .window(1)])

        let session = try #require(state.interactionMode[case: \.switcher]?.id)
        _ = state.reduce(.switcherInteraction(session: session, action: .query("Build")))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2)])

        _ = state.reduce(.switcherInteraction(session: session, action: .query("")))
        _ = state.reduce(.execute(command: .switcherMove(direction: .next)))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).selectedCandidate?.id, .window(3))

        let effects = state.reduce(.execute(command: .switcherAction(action: .minimize)))
        expectNoDifference(effects, [.performSystemCommand(windowID: 3, pid: 103, command: .minimize)])

        _ = state.reduce(.execute(command: .switcherOpen(slot: 2)))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2), .window(1)])
    }

    @Test func stripEdgePeekFindsOffscreenColumnsAndNamesTheColumnToCenter() throws {
        let columns = [
            StripColumn(members: [101], widthPolicy: .points(value: 700)), StripColumn(members: [102], widthPolicy: .points(value: 700)), StripColumn(members: [103], widthPolicy: .points(value: 700))
        ]
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let workspace = StripWorkspace(columns: columns).focusingColumn(0, viewportWidth: 1000, gap: 16)

        let peeks = workspace.edgePeeks(in: display, gap: 16)
        #expect(peeks.contains { peek in peek.index == 2 && peek.edge == .right })

        let trailing = try #require(peeks.first { peek in peek.index == 2 })
        expectNoDifference(trailing.column, columns[2].id)
    }

    @Test @MainActor func integrationAdaptersGateAndCleanUpSafelyWithoutLiveProbes() { #expect(ActiveGlassPanel(glassVariant: { nil }).allowsKeyFocus) }

    @Test @MainActor func proxyGeometryLocalizesAndYFlipsWhenCanvasBoundsProvided() throws {
        let item = ProxyAnimationItem(
            id: 42, proxy: WindowProxyInstanceInput(bounds: CGRect(x: 150, y: 800, width: 300, height: 150), targetBounds: CGRect(x: 200, y: 250, width: 100, height: 50), progress: 0.25), mode: .card,
            direction: .vanish)
        let canvas = CGRect(x: 100, y: 200, width: 1000, height: 800)
        let localized = item.instance(in: canvas)
        expectNoDifference(localized.bounds, CGRect(x: 50, y: 50, width: 300, height: 150))
        expectNoDifference(localized.targetBounds, CGRect(x: 100, y: 700, width: 100, height: 50))

        let controller = ProxyAnimatorController(strategy: .metalProxyShader, presenter: .headless)
        try controller.update([item], on: canvas)
        #expect(controller.isVisible)
        controller.dismiss()
    }

    @Test func stripEdgePeekBandsSitOnTheDisplayEdgeInsideTheirMargins() throws {
        let columns = [
            StripColumn(members: [101], widthPolicy: .points(value: 700)), StripColumn(members: [102], widthPolicy: .points(value: 700)), StripColumn(members: [103], widthPolicy: .points(value: 700))
        ]
        let display = CGRect(x: 100, y: 200, width: 1000, height: 800)
        let workspace = StripWorkspace(columns: columns).focusingColumn(0, viewportWidth: 1000, gap: 16)
        let config = WorkspaceNavigationConfiguration(peekSize: 4, marginRatio: 0.1)
        let trailing = try #require(workspace.edgePeeks(in: display, gap: 16).first { peek in peek.edge == .right })
        let band = config.band(along: trailing.edge, of: display.size)
        expectNoDifference(band.minX, 996)
        expectNoDifference(band.minY, 80)
    }

    @Test func zoneGridOperationsSplitMergeDividerAndCaptureSelectionStayConsistent() throws {
        let initialGrid = GridZoneModel(rowsPercents: [1], columnsPercents: [0.5, 0.5], cellChildMap: [[0, 1]])
        let editor = ZoneEditorModel(layout: ZoneLayout(name: "Split Test", kind: .grid(initialGrid)), referenceSize: CGSize(width: 1200, height: 800))

        let splitRight = editor.applying(.split(1, along: .horizontal))
        let gridAfterVertical = try #require(splitRight.mode.grid)
        expectNoDifference(gridAfterVertical.columns, 3)
        expectNoDifference(gridAfterVertical.cellChildMap, [[0, 1, 2]])

        let splitHorizontal = splitRight.applying(.split(1, along: .vertical))
        let gridAfterHorizontal = try #require(splitHorizontal.mode.grid)
        expectNoDifference(gridAfterHorizontal.rows, 2)
        expectNoDifference(gridAfterHorizontal.cellChildMap.flatMap(\.self).max(), 3)

        let movedDivider = splitRight.applying(.moveDivider(0, along: .horizontal, to: 0.25))
        let movedGrid = try #require(movedDivider.mode.grid)
        let delta = abs(movedGrid.columnsPercents[0] - 0.25)
        let tolerance = 0.001
        #expect(delta < tolerance)

        let merged = splitRight.applying(.merge([1, 2]))
        expectNoDifference(try #require(merged.mode.grid).cellChildMap, [[0, 1, 1]])

        let displayRect = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let candidate = DesktopCaptureCandidate(
            id: 7, bundleID: "com.apple.Safari", title: "Safari", frame: CGRect(x: 0, y: 0, width: 600, height: 400),
            displayFrame: DisplayFrame(id: 1, bounds: displayRect, uuid: UUID(), usableBounds: displayRect, scale: 2))
        let capture = DesktopCaptureEditorModel<Int>(name: "Work", displays: [], windows: [candidate])
        expectNoDifference(capture.selectedID, 7)
    }

    @Test @MainActor func focusBorderAndRadialControllersHonorHeadlessCapabilitiesAndUpdates() throws {
        let capabilities: Set<OverlayCapability> = []
        let focusController = FocusBorderOverlayController(
            configuration: FocusBorderConfiguration(style: .rotatingGradient, glowRadius: 8, fadeDuration: 0), capabilities: capabilities, presenter: .headless)
        try focusController.show(DesktopFixtures.makeWindow(id: 1, frame: CGRect(x: 100, y: 100, width: 400, height: 300)), on: nil)
        #expect(focusController.isVisible)
        focusController.hide()
        #expect(!focusController.isVisible)

        let radialController = RadialMenuOverlayController(configuration: RadialMenuConfiguration(size: CGSize(width: 240, height: 240), cornerRadius: 24), presenter: .headless, onTap: {})
        #expect(!radialController.isVisible)
        radialController.show(RadialState(origin: CGPoint(x: 300, y: 300), slotCount: 8, currentSlot: 1), selection: nil, metrics: .standard)
        #expect(radialController.isVisible)
        radialController.hide()
        #expect(!radialController.isVisible)

        let stripController = WorkspaceNavigationController(presenter: .headless, send: { _ in })
        #expect(!stripController.isVisible)
    }
}
