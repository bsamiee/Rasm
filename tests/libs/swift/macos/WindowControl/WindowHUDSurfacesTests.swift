internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import OverlayLayout
internal import Rendering
internal import SwiftUI
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowHUDSurfacesTests {
    @Test func anArrangedWindowIsMeasuredWithinItsDisplay() {
        let item = WindowArrangementItem(id: 7, title: "Editor", frame: CGRect(x: 200, y: 100, width: 400, height: 300))
        expectNoDifference(item.normalizedRect(within: CGRect(x: 0, y: 0, width: 800, height: 600)), CGRect(x: 0.25, y: 1.0 / 6, width: 0.5, height: 0.5))
    }

    @Test func aWindowDraggedDownInQuartzMovesDownInAppKit() { expectNoDifference(CGPoint(x: 100, y: 500).moved(byQuartz: CGSize(width: 40, height: 25)), CGPoint(x: 140, y: 475)) }

    @Test(arguments: [(0, SIMD2<Float>(0, -1)), (2, SIMD2(1, 0)), (4, SIMD2(0, 1)), (6, SIMD2(-1, 0))]) func theMenuLightsTheSlotItRuns(slot: Int, direction: SIMD2<Float>) {
        let configuration = RadialMenuConfiguration()
        let viewport = HUDOverlayViewport(size: configuration.canvasSize(for: .standard, pixelScale: 2), pixelScale: 2)
        let state = RadialState(origin: .zero, slotCount: 8, currentSlot: slot)
        let axis = state.uniforms(metrics: .standard, selected: true, configuration: configuration, viewport: viewport, context: EffectContext(), entry: 1).sectorAxis
        #expect(abs(axis.x - direction.x) < 1e-4 && abs(axis.y - direction.y) < 1e-4)
    }

    @Test func zonePreviewResolvesOriginsAndSpannedTargets() {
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
    }

    @Test func previewClipsThePaddedEntranceAndTargetAtEachDisplayBoundary() {
        let displays = [DesktopFixtures.primaryDisplay, DesktopFixtures.secondaryDisplay]
        let target = CGRect(x: 1_820, y: 200, width: 500, height: 800)
        let preview = ZonePreviewSnapshot(displayID: 2, canvasBounds: target, zoneRects: [target], activeIndices: [0], displays: displays)
        let surfaces = preview.surfaces(from: CGRect(x: 1_700, y: 120, width: 10, height: 10), padding: 12)
        expectNoDifference(surfaces.map(\.0), displays.map(\.id))
        expectNoDifference(surfaces.map(\.1), [CGRect(x: 1_688, y: 108, width: 232, height: 904), CGRect(x: 1_920, y: 108, width: 412, height: 792)])
    }

    @Test(arguments: [(FocusBorderAlignment.inside, CGFloat(0), CGFloat(0)), (.center, 0, 2), (.outside, 0, 4), (.inside, 6, 18), (.center, 6, 20), (.outside, 6, 22)]) func aBorderKeepsRoomForItsGlow(
        alignment: FocusBorderAlignment, glow: CGFloat, margin: CGFloat
    ) { expectNoDifference(FocusBorderConfiguration(alignment: alignment, thickness: 4, glowRadius: glow).margin, margin) }

    @Test func aBorderIsDrawnInStripsThatLeaveTheMiddleOfItsWindowOut() {
        let border = FocusBorderConfiguration(thickness: 2)
        let strips = border.strips(of: CGSize(width: 800, height: 600), around: CGRect(x: 10, y: 10, width: 780, height: 580), radii: .uniform(16))
        expectNoDifference(
            strips,
            [CGRect(x: 0, y: 0, width: 800, height: 24), CGRect(x: 0, y: 576, width: 800, height: 24), CGRect(x: 0, y: 24, width: 24, height: 552), CGRect(x: 776, y: 24, width: 24, height: 552)])
        expectNoDifference(border.strips(of: CGSize(width: 40, height: 30), around: CGRect(x: 10, y: 10, width: 20, height: 10), radii: .uniform(16)), [CGRect(x: 0, y: 0, width: 40, height: 30)])
    }

    @Test(arguments: [
        (FocusBorderStyle.rotatingGradient, SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1)), (.aurora, SIMD4<Float>(0.45, 0.4125, 0.4125, 1), SIMD4<Float>(1, 0.1375, 0.1375, 1)),
        (.sheen, SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1))
    ]) func aTurningBorderHasTheColorsOfItsShader(style: FocusBorderStyle, edge: SIMD4<Float>, middle: SIMD4<Float>) {
        let tones = FocusBorderConfiguration(style: style).tones(from: SIMD4(1, 0, 0, 1), to: SIMD4(0, 0, 1, 1), samples: 2)
        let differences = [tones[0].color - edge, tones[1].color - middle, tones[2].color - edge]
        #expect(differences.allSatisfy { difference in abs(difference.min()) < 1e-5 && abs(difference.max()) < 1e-5 })
    }

    @Test(arguments: [(WindowProxyFlags.continuousCorners, true), (WindowProxyFlags([.continuousCorners, .reduceMotion]), false)]) func aWindowStaysInPlaceUnderReducedMotion(
        flags: WindowProxyFlags, moves: Bool
    ) {
        let proxy = WindowProxyInstanceInput(
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600), targetBounds: CGRect(x: 480, y: 16, width: 40, height: 40), progress: 0.5, cornerRadii: .uniform(16), flags: flags)
        expectNoDifference(ProxyAnimationItem(id: 99, proxy: proxy, mode: .genie).transform != .identity, moves)
    }

    @Test func proxyGeometryLocalizesAndYFlipsWhenCanvasBoundsProvided() {
        let item = ProxyAnimationItem(
            id: 42,
            proxy: WindowProxyInstanceInput(
                bounds: CGRect(x: 150, y: 800, width: 300, height: 150), targetBounds: CGRect(x: 200, y: 250, width: 100, height: 50), progress: 0.25, cornerRadii: .uniform(16)), mode: .card,
            direction: .vanish)
        let canvas = CGRect(x: 100, y: 200, width: 1000, height: 800)
        let localized = item.instance(in: canvas)
        expectNoDifference(localized.bounds, CGRect(x: 50, y: 50, width: 300, height: 150))
        expectNoDifference(localized.targetBounds, CGRect(x: 100, y: 700, width: 100, height: 50))

        var appearing = item
        appearing.direction = .appear
        expectNoDifference(appearing.instance(in: canvas).progress, 0.75)
        expectNoDifference(appearing.alpha, 0.25)
    }

    @Test func desktopCaptureNormalizesOnlyIncludedWindowsInsideTheUsableDisplay() {
        let display = DesktopFixtures.secondaryDisplay
        let window = DesktopFixtures.makeWindow(id: 10, frame: CGRect(x: 2640, y: 40, width: 720, height: 860), displayID: display.id)
        let included = DesktopCaptureCandidate(id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display)
        let excluded = DesktopCaptureCandidate<WindowSnapshot.ID>(id: 11, bundleID: window.bundleID, title: window.title, frame: display.bounds, display: display, isIncluded: false)
        let layout = ZoneLayout(name: "Dual", kind: .columns(count: 2))
        let capture = DesktopCaptureEditorModel(name: layout.name, displays: [display], windows: [included, excluded], activeLayout: layout)
        let expected = WorkspaceAppSnapshot(
            bundleID: window.bundleID, displayUUID: display.uuid, normalizedFrame: CGRect(x: 0.5, y: 0, width: 0.5, height: 1), zoneIndices: [1], windowTitle: window.title)
        expectNoDifference(capture.snapshot.apps, [expected])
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

        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2), .window(3), .window(1)])

        let session = try #require(state.interactionMode[case: \.switcher]?.id)
        _ = state.reduce(.input(.switcher(.acted(.query("Build"), from: .panel(session)))))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2)])

        _ = state.reduce(.input(.switcher(.acted(.query(""), from: .panel(session)))))
        _ = state.reduce(.execute(command: .switcher(.move(direction: .next))))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).selectedCandidate?.id, .window(3))

        let effects = state.reduce(.execute(command: .switcher(.perform(command: .minimize))))
        expectNoDifference(effects, [.performSystemCommand(windowID: 3, pid: 103, command: .minimize)])

        _ = state.reduce(.execute(command: .switcher(.open(slot: 2))))
        expectNoDifference(try #require(state.interactionMode[case: \.switcher]).items.map(\.id), [.window(2), .window(1)])
    }

    @Test func stripEdgePeekIdentifiesTheOffscreenColumnAndPositionsItsBandInsideTheMargin() throws {
        let display = CGSize(width: 1000, height: 800)
        let workspace = StripWorkspace(columns: (101...103).map { member in StripColumn(members: [member], width: .points(value: 700)) }, in: display, policy: StripLayoutPolicy(gap: 16))
        let config = WorkspaceNavigationConfiguration(peekSize: 4, marginRatio: 0.1)
        let trailing = try #require(workspace.edgePeeks().first { peek in peek.index == 2 })
        expectNoDifference(trailing.edge, .right)
        expectNoDifference(trailing.column, workspace.columns[2].id)
        let band = config.band(along: trailing.edge, of: display)
        expectNoDifference(band.minX, 996)
        expectNoDifference(band.minY, 80)
    }

    @Test @MainActor func undoAndRedoStepThroughZoneEdits() {
        let (undo, first) = (UndoManager(), ZoneEditorModel(layout: ZoneLayout(name: "Undo", kind: .columns(count: 2)), referenceSize: CGSize(width: 1_000, height: 500)))
        undo.groupsByEvent = false
        let second = first.applying(.split(0, along: .vertical))
        var model = second
        undo.beginUndoGrouping()
        undo.registerUndo(of: Binding(get: { model }, set: { next in model = next }), from: first, to: second, named: "Split")
        undo.endUndoGrouping()
        undo.undo()
        expectNoDifference(model, first)
        undo.redo()
        expectNoDifference(model, second)
    }

    @Test func aStartShowsTheWindowsThatACrashLeftHiddenAndNoOther() {
        let hidden = [HiddenWindow(id: 1, pid: 70, alpha: 0.9), HiddenWindow(id: 2, pid: 70, alpha: 1), HiddenWindow(id: 3, pid: 70, alpha: 1)]
        let owners: [CGWindowID: pid_t] = [1: 70, 2: 71]
        expectNoDifference(HiddenWindow.standing(hidden) { id in owners[id] }, [hidden[0]])
    }
}
