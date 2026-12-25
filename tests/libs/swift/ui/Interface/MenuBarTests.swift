internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Gauge {
    var width: CGFloat

    init(width: CGFloat) { self.width = width }
}

private struct StatusItemSchemeFill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View { colorScheme == .dark ? Color(.sRGB, white: 1) : Color(.sRGB, white: 0) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MenuBarTests {
    @Test(arguments: [
        (true, Duration?.some(.seconds(2)), SessionAnswer.close), (false, .seconds(2), .open), (false, nil, .open), (true, nil, .close), (false, .milliseconds(20), .keep),
        (true, .milliseconds(20), .keep), (false, .milliseconds(500), .open)
    ]) func onePressOfAStatusItemGetsOneAnswer(isPresented: Bool, sinceChange: Duration?, answer: SessionAnswer) {
        #expect(SessionAnswer(isPresented: isPresented, sinceChange: sinceChange, pressLength: .milliseconds(500)) == answer)
        #expect(SessionAnswer(isPresented: isPresented, sinceChange: sinceChange, pressLength: .milliseconds(500), opensContextMenu: true) == .contextMenu)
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

    @MainActor private func ink(of glyph: some View) throws -> (pixels: Set<[Int]>, width: Int, height: Int) {
        let raster = try Offscreen().raster(of: glyph)
        return (Set(product(0..<raster.width, 0..<raster.height).filter { x, y in raster[x, y].w > 127 }.map { x, y in [x, y] }), raster.width, raster.height)
    }

    @MainActor @Test(arguments: [(StatusItemGlyph<EmptyView>.Badge?.some(.dot), true), (.pill("3"), true), (nil, false)]) func badgeIsDrawnInItsOwnCornerAlone(
        badge: StatusItemGlyph<EmptyView>.Badge?, isAtTheTop: Bool
    ) throws {
        let (pixels, width, height) = try ink(of: StatusItemGlyph<EmptyView>(badge: badge, hasStatusDot: !isAtTheTop))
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

    // --- [LABELS]

    @MainActor @Test(.timeLimit(.minutes(1))) func labelIsDrawnAgainWhenAValueItReadsChanges() async throws {
        let gauge = Gauge(width: 10)
        let renderer = StatusItemLabelRenderer { Rectangle().frame(width: gauge.width, height: 10) }
        var changes = renderer.changes().makeAsyncIterator()
        expectNoDifference(renderer.image(height: nil, renderingMode: .template)?.size, CGSize(width: 10, height: 10))
        gauge.width = 30
        #expect(await changes.next() != nil)
        expectNoDifference(renderer.image(height: nil, renderingMode: .template)?.size, CGSize(width: 30, height: 10))
    }

    @MainActor @Test(arguments: [(NSAppearance.Name.aqua, UInt8(0)), (.darkAqua, 255)]) func coloredLabelFollowsTheAppearanceItIsDrawnIn(name: NSAppearance.Name, white: UInt8) throws {
        let renderer = StatusItemLabelRenderer { StatusItemSchemeFill().frame(width: 4, height: 4) }
        let image = try #require(renderer.image(height: nil, renderingMode: .original))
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

    @Test func storedPlaceOfAnItemOutlivesTheItem() throws {
        let name = UUID().uuidString
        let domain = "MenuBarTests.\(name)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let (visible, position) = (StatusItemPreferenceKeys.visibleKey(autosaveName: name), StatusItemPreferenceKeys.preferredPositionKey(autosaveName: name))
        defaults.set(false, forKey: visible)
        defaults.set(184.5, forKey: position)
        let preserved = StatusItemPreferenceKeys.preservedValues(for: name, in: defaults)
        defaults.set(true, forKey: visible)
        defaults.removeObject(forKey: position)
        StatusItemPreferenceKeys.restore(preserved, into: defaults)
        expectNoDifference(defaults.object(forKey: visible) as? Bool, false)
        expectNoDifference(defaults.object(forKey: position) as? Double, 184.5)
    }

    @MainActor @Test func cardItemRunsItsClosureOnlyWhileItIsAvailable() {
        var (isAvailable, runs) = (false, 0)
        let item = StatusMenuItem("Inspect", isAvailable: { isAvailable }, perform: { runs += 1 }, label: { Text("Inspect") })
        let menu = NSMenu()
        menu.addItem(item)
        menu.update()
        #expect(!item.isEnabled)
        isAvailable = true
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
        main.installEditMenu()
        let edit = try #require(main.items.first?.submenu)
        let copy = try #require(edit.items.first { $0.action == #selector(NSText.copy(_:)) })
        main.installEditMenu()
        expectNoDifference(main.items.count, 1)
        #expect(main.items.first?.submenu === edit)
        expectNoDifference(copy.keyEquivalent, "c")
        #expect(copy.target == nil)
    }
}
