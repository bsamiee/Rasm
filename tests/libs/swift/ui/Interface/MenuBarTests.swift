internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Darwin
internal import Fixtures
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class ItemSettings { var isVisible: Bool? }

@MainActor @Observable private final class Gauge {
    var width: CGFloat

    init(width: CGFloat) { self.width = width }
}

private struct StatusItemSchemeFill: View {
    @Environment(\.colorScheme) private var colorScheme

    let lightSide: CGFloat

    var body: some View {
        let isDark = colorScheme == .dark
        Color(.sRGB, white: isDark ? 1 : 0).frame(width: isDark ? 4 : lightSide, height: isDark ? 4 : lightSide)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MenuBarTests {
    @Test @MainActor func detachedWindowsShareTheDocumentUndoManager() {
        let history = UndoManager()
        let panels = StatusItemPanels(undoManager: history)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        #expect(panels.windowWillReturnUndoManager(window) === history)
        #expect(StatusItemPanels().windowWillReturnUndoManager(window) == nil)
    }

    // --- [SESSIONS]

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [(Bool?.none, false, false), (false, true, false), (true, false, true)]) func itemVisibilityFollowsTheSettingAndLeavesAnUnspecifiedChoiceAlone(
        requested: Bool?, stored: Bool, expected: Bool
    ) async throws {
        let settings = ItemSettings()
        settings.isVisible = requested
        let item = StatusItemSession(autosaveName: UUID().uuidString, opening: .menu(NSMenu())) { SwiftUI.Color.clear }
        item.isVisible = stored
        let follow = item.configure(behavior: .removalAllowed, isVisible: { settings.isVisible })
        #expect(item.behavior == .removalAllowed)
        #expect(item.isVisible == expected)
        let observation = Task(operation: follow)
        defer { observation.cancel() }
        settings.isVisible = !expected
        try #require(await Observations { item.isVisible }.contains(!expected))
        settings.isVisible = expected
        try #require(await Observations { item.isVisible }.contains(expected))
        #expect(!item.isPresented)
    }

    @Test @MainActor func anUninstalledItemCannotOpenItsPanel() {
        let panel = SurfacePanel(profile: .popover, host: PanelHost(offscreen: .detached)) { SwiftUI.Color.clear }
        panel.prepare(at: .frame(CGRect(x: 10, y: 10, width: 80, height: 60)))
        let item = StatusItemSession(autosaveName: UUID().uuidString, opening: .panel(panel)) { SwiftUI.Color.clear }
        item.isPresented = true
        #expect(!panel.isPresented)
        #expect(!item.isMenuTracking)
    }

    @Test(arguments: [
        (SessionAnswer.Presentation.attached, Duration?.some(.seconds(2)), SessionAnswer.close), (.hidden, .seconds(2), .open), (.hidden, nil, .open), (.attached, nil, .close),
        (.hidden, .milliseconds(20), .cancel), (.attached, .milliseconds(20), .attach), (.hidden, .milliseconds(500), .open), (.pinned, .milliseconds(20), .cancel), (.unattached, nil, .attach),
        (.pinned, nil, .close)
    ]) func onePressOfAStatusItemGetsOneAnswer(presentation: SessionAnswer.Presentation, sinceChange: Duration?, answer: SessionAnswer) {
        #expect(SessionAnswer(presentation, sinceChange: sinceChange, pressLength: .milliseconds(500)) == answer)
        #expect(SessionAnswer(presentation, sinceChange: sinceChange, pressLength: .milliseconds(500), opensContextMenu: true) == .contextMenu)
    }

    @Test(arguments: [
        (Bool?.none, CGRect?.none, StatusItemPlacement.removed), (false, CGRect(x: 1300, y: 948, width: 28, height: 24), .removed), (true, nil, .unplaced), (true, .zero, .unplaced),
        (true, CGRect(x: 1300, y: 948, width: 28, height: 24), .placed), (true, CGRect(x: -420, y: 960, width: 28, height: 20), .placed), (true, CGRect(x: 0, y: 0, width: 28, height: 24), .unplaced),
        (true, CGRect(x: 700, y: -33, width: 28, height: 24), .unplaced)
    ]) func statusItemIsPlacedOnlyInsideAMenuBar(isVisible: Bool?, frame: CGRect?, expected: StatusItemPlacement) {
        let menuBars = [CGRect(x: 0, y: 944, width: 1512, height: 38), CGRect(x: -1920, y: 958, width: 1920, height: 24)]
        #expect(StatusItemPlacement(isVisible: isVisible, frame: frame, menuBars: menuBars) == expected)
    }

    // --- [GLYPHS]

    @MainActor @Test(arguments: [(StatusItemBadge?.some(.dot), true), (.capsule("3"), true), (nil, false)]) func badgeIsDrawnInItsOwnCornerAlone(badge: StatusItemBadge?, isAtTheTop: Bool) throws {
        let (pixels, width, height) = try ink(of: StatusItemGlyph(badge: badge, hasStatusDot: !isAtTheTop))
        #expect(!pixels.isEmpty)
        expectNoDifference(pixels.filter { pixel in pixel[0] < width / 3 || (isAtTheTop ? pixel[1] > height * 2 / 3 : pixel[1] < height / 3) }, [])
    }

    @MainActor @Test func badgeCutsItsHaloOutOfTheArtwork() throws {
        let artwork = { Rectangle() }
        let (plain, dotted) = try (ink(of: StatusItemGlyph(artwork: artwork)).pixels, ink(of: StatusItemGlyph(hasStatusDot: true, artwork: artwork)).pixels)
        #expect(!plain.subtracting(dotted).isEmpty)
    }

    @Test func sparklineRisesWithItsValueAndHoldsAnUnreadableOneAtTheFloor() {
        let sparkline = StatusItemSparkline(values: [.nan, -0.5, 0, 0.5, 1, 2.5, .infinity], metrics: StatusItemMetrics(), scale: 2)
        expectNoDifference(sparkline.columns(in: CGRect(x: 0, y: 0, width: 28, height: 12)).map(\.height), [0.5, 0.5, 0.5, 6, 12, 12, 0.5])
    }

    @Test func crowdedSparklineKeepsItsNewestValuesInColumnsWideEnoughToSee() {
        let sparkline = StatusItemSparkline(values: Array(repeating: 0, count: 23) + [1], metrics: StatusItemMetrics(), scale: 2)
        let columns = sparkline.columns(in: CGRect(x: 0, y: 0, width: 36, height: 12))
        expectNoDifference(columns.count, 18)
        expectNoDifference(columns.last?.height, 12)
        expectNoDifference(columns.filter { column in (column.minX * 2).truncatingRemainder(dividingBy: 1) != 0 }, [])
    }

    @Test func columnsOfAWidthThatDoesNotDivideMeetOnWholePixels() {
        let metrics = StatusItemMetrics(sparklineColumnFraction: 1, sparklineMinimumColumnWidth: 1)
        let columns = StatusItemSparkline(values: [1, 1], metrics: metrics, scale: 1).columns(in: CGRect(x: 0, y: 0, width: 5, height: 10))
        expectNoDifference(columns.map { column in [column.minX, column.maxX] }, [[0, 3], [3, 5]])
    }

    @MainActor private func ink(of glyph: some View) throws -> (pixels: Set<[Int]>, width: Int, height: Int) {
        let raster = try Offscreen().raster(of: glyph)
        return (Set(product(0..<raster.width, 0..<raster.height).filter { x, y in raster[x, y].w > 127 }.map { x, y in [x, y] }), raster.width, raster.height)
    }

    // --- [LABELS]

    @MainActor @Test(.timeLimit(.minutes(1))) func labelIsDrawnAgainWhenAValueItReadsChanges() async throws {
        let gauge = Gauge(width: 10)
        let renderer = StatusItemLabelRenderer { Rectangle().frame(width: gauge.width, height: 10) }
        var changes = renderer.changes().makeAsyncIterator()
        expectNoDifference(renderer.image(height: nil, renderingMode: .template)?.size, CGSize(width: 10, height: 10))
        gauge.width = 30
        try await changes.requireNext()
        expectNoDifference(renderer.image(height: nil, renderingMode: .template)?.size, CGSize(width: 30, height: 10))
        gauge.width = 12
        try await changes.requireNext()
        expectNoDifference(renderer.image(height: nil, renderingMode: .template)?.size, CGSize(width: 12, height: 10))
    }

    @MainActor @Test(arguments: [(.aqua, 4, 0), (.darkAqua, 4, 255), (.aqua, 0, 255)] as [(NSAppearance.Name, CGFloat, UInt8)]) func aColoredLabelTakesTheDrawingOfItsAppearanceOrTheOnlyOneItHas(
        name: NSAppearance.Name, lightSide: CGFloat, white: UInt8
    ) throws {
        let image = try #require(StatusItemLabelRenderer { StatusItemSchemeFill(lightSide: lightSide) }.image(height: nil, renderingMode: .original))
        let appearance = try #require(NSAppearance(named: name))
        let raster = try Raster(
            CGImage.drawn(width: 4, height: 4) { context in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                appearance.performAsCurrentDrawingAppearance { image.draw(in: CGRect(x: 0, y: 0, width: 4, height: 4)) }
                NSGraphicsContext.restoreGraphicsState()
            })
        #expect(raster[2, 2] == SIMD4(white, white, white, 255))
        #expect(!image.isTemplate)
    }

    // --- [MENUS]

    @Test(.temporaryFolder) func storedPlaceOfAnItemOutlivesTheItem() async throws {
        let folder = try TemporaryFolder.current.url
        await #expect(processExitsWith: .success) { [folder = folder as URL] in
            let home = folder.path(percentEncoded: false)
            try #require(unsafe setenv("HOME", home, 1) == 0)
            try #require(unsafe setenv("CFFIXED_USER_HOME", home, 1) == 0)
            let name = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: "MenuBarTests.\(name)"))
            let (visible, position) = ("NSStatusItem Visible \(name)", "NSStatusItem Preferred Position \(name)")
            defaults.set(false, forKey: visible)
            defaults.set(184.5, forKey: position)
            defaults.withPreservedStatusItem(named: name) {
                defaults.set(true, forKey: visible)
                defaults.removeObject(forKey: position)
            }
            expectNoDifference(defaults.object(forKey: visible) as? Bool, false)
            expectNoDifference(defaults.object(forKey: position) as? Double, 184.5)
        }
    }

    @MainActor @Test func cardItemRunsItsClosureOnlyWhileItIsAvailable() {
        let gauge = Gauge(width: 0)
        var runs = 0
        let item = StatusMenuItem("Inspect", isAvailable: { gauge.width > 0 }, perform: { runs += 1 }, label: { Text("Inspect") })
        let menu = NSMenu()
        menu.addItem(item)
        menu.update()
        #expect(!item.isEnabled)
        gauge.width = 1
        menu.update()
        #expect(item.isEnabled)
        #expect(item.target === item)
        #expect(item.action == #selector(StatusMenuItem.run))
        item.run()
        expectNoDifference(runs, 1)
    }

    @MainActor @Test func interactiveMenuAsksItsOwnerAboutAKeyFirst() throws {
        let menu = InteractiveStatusMenu(title: "Status")
        menu.onKeyEquivalent = { event in event.charactersIgnoringModifiers == "r" }
        let events = try ["r", "x"].map { key in
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                    keyCode: 0))
        }
        expectNoDifference(events.map(menu.performKeyEquivalent), [true, false])
    }

    @MainActor @Test func installingAnEditMenuPreservesExistingResponderActions() throws {
        let main = NSMenu()
        let edit = main.installEditMenu()
        let copy = try #require(edit.items.first { $0.action == #selector(NSText.copy(_:)) })
        let existing = main.installEditMenu()
        #expect(existing === edit)
        expectNoDifference(main.items.count, 1)
        #expect(main.items.first?.submenu === edit)
        expectNoDifference(copy.keyEquivalent, "c")
        #expect(copy.target == nil)
    }
}
