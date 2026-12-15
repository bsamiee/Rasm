internal import AppKit
internal import Containers
internal import CustomDump
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

struct MenuBarTests {
    @Test func statusItemVisibilityProbeClassifiesAllStatesAndNegativeXDisplays() {
        let pid: pid_t = 9001
        let leftDisplayStrip = DisplayMenuBarStrip(displayID: 2, quartzRect: CGRect(x: -1920, y: 0, width: 1920, height: 24))
        let primaryStrip = DisplayMenuBarStrip(displayID: 1, quartzRect: CGRect(x: 0, y: 0, width: 1512, height: 38))
        let strips = [leftDisplayStrip, primaryStrip]

        let hidden = StatusItemVisibilityProbe.classify(isItemVisible: false, ownerPID: pid, statusWindows: [], menuBarStrips: strips)
        expectNoDifference(hidden, .hiddenNoProxy)

        let blocked = StatusItemVisibilityProbe.classify(isItemVisible: true, ownerPID: pid, statusWindows: [], menuBarStrips: strips)
        expectNoDifference(blocked, .blockedBySystem)

        let negativeXVisible = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid, statusWindows: [StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: -420, y: 2, width: 28, height: 20), alpha: 1, zOrder: 1)],
            menuBarStrips: strips)
        expectNoDifference(negativeXVisible, .visible)

        let occluded = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid,
            statusWindows: [
                StatusLayerWindowSnapshot(ownerPID: 5555, bounds: CGRect(x: 900, y: 0, width: 200, height: 38), alpha: 1, zOrder: 0),
                StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: 950, y: 4, width: 28, height: 22), alpha: 1, zOrder: 2)
            ], menuBarStrips: strips)
        expectNoDifference(occluded, .displacedByManager)

        let displacedOffBar = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid, statusWindows: [StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: 500, y: -200, width: 28, height: 22), alpha: 1, zOrder: 1)],
            menuBarStrips: strips)
        expectNoDifference(displacedOffBar, .displacedByManager)
    }

    @MainActor @Test func statusItemGlyphSnapsPixelGridAndEnforcesBoundedLRUCache() {
        expectNoDifference(StatusItemPixelGrid.snap(10.23, scale: 2), 10)
        expectNoDifference(StatusItemPixelGrid.snap(10.26, scale: 2), 10.5)

        let sanitized = StatusItemGlyphSpec(sparklineValues: [Double.nan, -0.5, 0.4, 2.5, Double.infinity])
        expectNoDifference(sanitized.sparklineValues, [0, 0, 0.4, 1, 0])

        let oversizedSparkline = Array(repeating: 0.75, count: 24)
        let columns = StatusItemPixelGrid.sparklineColumnRects(values: oversizedSparkline, in: CGRect(x: 0, y: 0, width: 36, height: 12), scale: 2)
        expectNoDifference(columns.count, 18)

        let renderer = StatusItemGlyphRenderer()
        let smaller = renderer.image(for: sanitized, barHeight: sanitized.pointHeight / 2)
        expectNoDifference(smaller.size, CGSize(width: sanitized.pointWidth / 2, height: sanitized.pointHeight / 2))
        let restored = renderer.image(for: sanitized)
        expectNoDifference(restored.size, sanitized.pointSize)
        #expect(restored.isTemplate)
        (0..<StatusItemGlyphRenderer.maximumCacheCount).forEach { index in
            let spec = StatusItemGlyphSpec(badge: index.isMultiple(of: 2) ? .dot : .pill("\(index)"), stackedLines: StatusItemStackedLines(top: "\(index)", bottom: "ms"), sparklineValues: [0.2, 0.8])
            _ = renderer.image(for: spec)
        }
        expectNoDifference(renderer.cache.count, StatusItemGlyphRenderer.maximumCacheCount)
        let evicted = renderer.cache[sanitized] == nil
        #expect(evicted)

        let baseImage = NSImage(size: CGSize(width: 16, height: 16))
        let customSpec = StatusItemGlyphSpec(badge: .pill("3"), hasStatusDot: true)
        let firstComposite = renderer.image(baseImage: baseImage, spec: customSpec)
        let secondComposite = renderer.image(baseImage: baseImage, spec: customSpec)
        let sizeMatches = firstComposite.size == customSpec.pointSize
        let customUncached = renderer.cache[customSpec] == nil
        #expect(firstComposite.isTemplate)
        #expect(sizeMatches)
        #expect(firstComposite !== secondComposite)
        #expect(customUncached)
    }

    @MainActor @Test(.temporaryDirectory) func preferencePreservationAndHostedMenuOrdering() throws {
        let folder = try #require(TemporaryDirectory.current)
        let defaults = try #require(UserDefaults(suiteName: folder.appending(component: "preferences").path(percentEncoded: false)))
        let name = folder.lastPathComponent
        let visibleKey = StatusItemPreferenceKeys.visibleKey(autosaveName: name)
        let positionKey = StatusItemPreferenceKeys.preferredPositionKey(autosaveName: name)
        defaults.set(false, forKey: visibleKey)
        defaults.set(184.5, forKey: positionKey)

        let preserved = StatusItemPreferenceKeys.preservedValues(for: name, in: defaults)
        defaults.set(true, forKey: visibleKey)
        StatusItemPreferenceKeys.restore(preserved, into: defaults)
        expectNoDifference(defaults.bool(forKey: visibleKey), false)
        expectNoDifference(defaults.double(forKey: positionKey), 184.5)

        let glyph = NSImage(size: NSSize(width: 14, height: 14))
        let automaticItem = HostedMenu.makeMenuItem(title: "Inspect", image: glyph)
        let item = HostedMenu.makeMenuItem(title: "Inspect", image: glyph, preferredImageVisibility: .visible, badge: NSMenuItemBadge(count: 3), keyEquivalent: "i")
        item.isEnabled = true
        expectNoDifference(automaticItem.preferredImageVisibility, .automatic)
        expectNoDifference(item.preferredImageVisibility, .visible)
        #expect(item.image === glyph)
        #expect(item.badge != nil)

        let cache = MenuRowHeightCache<String>()
        let cardRow = HostedMenuCardRow(rootView: HostedMenuCardContent(label: Text("Status"), accessory: EmptyView()))
        let font = NSFont.menuFont(ofSize: 0)
        (0..<140).forEach { index in
            let points = 30 + index % 10
            _ = cache.resolveHeight(for: "body-\(index)", in: cardRow, font: font, width: 280) { CGFloat(points) }
        }
        expectNoDifference(cache.count, MenuRowHeightCache<String>.maximumEntries)

        var measureCount = 0
        let firstMeasured = cache.resolveHeight(for: "Status", in: cardRow, font: font, width: 280) {
            measureCount += 1
            return 44
        }
        let secondMeasured = cache.resolveHeight(for: "Status", in: cardRow, font: font, width: 280) {
            measureCount += 1
            return 99
        }
        let resolvedOnce = firstMeasured == 44 && secondMeasured == 44 && measureCount == 1
        #expect(resolvedOnce)
        let differentLayoutHeight = cache.resolveHeight(for: "Status over two lines", in: cardRow, font: font, width: 280) { 62 }
        expectNoDifference(differentLayoutHeight, 62)

        cardRow.replant(into: item, width: 260) { font, width, measure in cache.resolveHeight(for: "Status", in: cardRow, font: font, width: width, measure: measure) }
        let rowViewMounted = item.view === cardRow
        let titlePreserved = item.title == "Inspect"
        #expect(titlePreserved)
        #expect(rowViewMounted)
        cardRow.updateHighlight(true)
        #expect(cardRow.isRowHighlighted)

        let interactiveMenu = InteractiveStatusMenu(title: "Status")
        var handledEvents = 0
        interactiveMenu.onKeyEquivalent = { event in
            handledEvents += 1
            return event.charactersIgnoringModifiers == "r"
        }
        let typed = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15)
        let keyEvent = try #require(typed)
        #expect(interactiveMenu.performKeyEquivalent(with: keyEvent))
        expectNoDifference(handledEvents, 1)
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
        let usesResponderChain = copy.target == nil
        #expect(usesResponderChain)
    }
}
