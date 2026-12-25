internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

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

    @MainActor private func ink(of spec: StatusItemGlyphSpec) throws -> Set<[Int]> {
        let glyph = StatusItemGlyphRenderer().image(for: spec)
        let (width, height) = (Int(spec.pointWidth) * 2, Int(spec.pointHeight) * 2)
        let raster = try Raster(
            CGImage.drawn(width: width, height: height) { context in
                context.scaleBy(x: 2, y: 2)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                glyph.draw(in: CGRect(origin: .zero, size: spec.pointSize))
                NSGraphicsContext.restoreGraphicsState()
            })
        return Set(product(0..<width, 0..<height).filter { x, y in raster[x, y].w > 127 }.map { x, y in [x, y] })
    }

    @MainActor @Test(arguments: [(StatusItemGlyphSpec(badge: .dot), true), (StatusItemGlyphSpec(badge: .pill("3")), true), (StatusItemGlyphSpec(hasStatusDot: true), false)])
    func badgeIsDrawnInItsOwnCornerAlone(spec: StatusItemGlyphSpec, isAtTheTop: Bool) throws {
        let drawn = try ink(of: spec)
        #expect(!drawn.isEmpty)
        let (width, height) = (Int(spec.pointWidth), Int(spec.pointHeight))
        expectNoDifference(drawn.filter { pixel in pixel[0] < width * 2 / 3 || (isAtTheTop ? pixel[1] > height * 4 / 3 : pixel[1] < height * 2 / 3) }, [])
    }

    @MainActor @Test func sparklineRisesWithItsValueAndHoldsAnUnreadableOneAtTheFloor() throws {
        let height = { (value: Double) in try Set(ink(of: StatusItemGlyphSpec(sparklineValues: [value])).map { $0[1] }).count }
        let heights = try [Double.nan, -0.5, 0, 0.5, 1, 2.5, .infinity].map(height)
        expectNoDifference(heights, [heights[2], heights[2], heights[2], heights[3], heights[4], heights[4], heights[2]])
        #expect(heights[2] < heights[3])
        #expect(heights[3] < heights[4])
    }

    @Test func crowdedSparklineKeepsItsNewestValuesInColumnsWideEnoughToSee() {
        let columns = StatusItemPixelGrid.sparklineColumnRects(values: Array(repeating: 0, count: 23) + [1], in: CGRect(x: 0, y: 0, width: 36, height: 12), scale: 2)
        expectNoDifference(columns.count, 18)
        expectNoDifference(columns.last?.height, 12)
        expectNoDifference(columns.filter { column in (column.minX * 2).truncatingRemainder(dividingBy: 1) != 0 }, [])
    }

    @MainActor @Test func leastRecentlyUsedGlyphIsDrawnAgain() {
        let renderer = StatusItemGlyphRenderer()
        let specs = (0...StatusItemGlyphRenderer.maximumCacheCount).map { StatusItemGlyphSpec(badge: .pill("\($0)")) }
        let first = renderer.image(for: specs[0])
        #expect(renderer.image(for: specs[0]) === first)
        specs.dropFirst().forEach { _ = renderer.image(for: $0) }
        #expect(renderer.image(for: specs[0]) !== first)
    }

    @MainActor @Test func glyphFitsAThinnerMenuBarAndKeepsItsProportion() {
        let spec = StatusItemGlyphSpec(badge: .dot)
        expectNoDifference(StatusItemGlyphRenderer().image(for: spec, barHeight: spec.pointHeight / 2).size, CGSize(width: spec.pointWidth / 2, height: spec.pointHeight / 2))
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
        let item = StatusMenuItem("Inspect", isAvailable: { isAvailable }, perform: { runs += 1 }) { Text("Inspect") }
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
