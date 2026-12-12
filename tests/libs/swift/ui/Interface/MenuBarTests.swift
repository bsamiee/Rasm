internal import AppKit
internal import Caching
internal import Encoding
internal import SwiftUI
internal import Testing
internal import TestSupport
@testable internal import Interface

@Suite("Windowing MenuBar") struct MenuBarTests {
    // --- [OPERATIONS] ------------------------------------------------------------------

    @Test func statusItemVisibilityProbeClassifiesAllStatesAndNegativeXDisplays() {
        let pid: pid_t = 9001
        let leftDisplayStrip = DisplayMenuBarStrip(displayID: 2, quartzRect: CGRect(x: -1920, y: 0, width: 1920, height: 24))
        let primaryStrip = DisplayMenuBarStrip(displayID: 1, quartzRect: CGRect(x: 0, y: 0, width: 1512, height: 38))
        let strips = [leftDisplayStrip, primaryStrip]

        let hidden = StatusItemVisibilityProbe.classify(isItemVisible: false, ownerPID: pid, statusWindows: [], menuBarStrips: strips)
        let isHiddenNoProxy = hidden == .hiddenNoProxy
        #expect(isHiddenNoProxy)

        let blocked = StatusItemVisibilityProbe.classify(isItemVisible: true, ownerPID: pid, statusWindows: [], menuBarStrips: strips)
        let isBlockedBySystem = blocked == .blockedBySystem
        #expect(isBlockedBySystem)

        let negativeXVisible = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid, statusWindows: [StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: -420, y: 2, width: 28, height: 20), alpha: 1, zOrder: 1)],
            menuBarStrips: strips)
        let isNegativeXVisible = negativeXVisible == .visible
        #expect(isNegativeXVisible)

        let occluded = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid,
            statusWindows: [
                StatusLayerWindowSnapshot(ownerPID: 5555, bounds: CGRect(x: 900, y: 0, width: 200, height: 38), alpha: 1, zOrder: 0),
                StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: 950, y: 4, width: 28, height: 22), alpha: 1, zOrder: 2)
            ], menuBarStrips: strips)
        let isOccludedDisplaced = occluded == .displacedByManager
        #expect(isOccludedDisplaced)

        let displacedOffBar = StatusItemVisibilityProbe.classify(
            isItemVisible: true, ownerPID: pid, statusWindows: [StatusLayerWindowSnapshot(ownerPID: pid, bounds: CGRect(x: 500, y: -200, width: 28, height: 22), alpha: 1, zOrder: 1)],
            menuBarStrips: strips)
        let isOffBarDisplaced = displacedOffBar == .displacedByManager
        #expect(isOffBarDisplaced)
    }

    @MainActor @Test func statusItemGlyphSnapsPixelGridAndEnforcesBoundedLRUCache() {
        let snappedFloor = StatusItemPixelGrid.snap(10.23, scale: 2) == 10
        let snappedHalf = StatusItemPixelGrid.snap(10.26, scale: 2) == 10.5
        #expect(snappedFloor)
        #expect(snappedHalf)

        let sanitized = StatusItemGlyphSpec(sparklineValues: [Double.nan, -0.5, 0.4, 2.5, Double.infinity])
        let sanitizedMatches = sanitized.sparklineValues == [0, 0, 0.4, 1, 0]
        #expect(sanitizedMatches)

        let oversizedSparkline = Array(repeating: 0.75, count: 24)
        let columns = StatusItemPixelGrid.sparklineColumnRects(values: oversizedSparkline, in: CGRect(x: 0, y: 0, width: 36, height: 12), scale: 2)
        let columnCountCapped = columns.count == 18
        #expect(columnCountCapped)

        let renderer = StatusItemGlyphRenderer()
        for index in 0..<70 {
            let spec = StatusItemGlyphSpec(badge: index.isMultiple(of: 2) ? .dot : .pill("\(index)"), stackedLines: StatusItemStackedLines(top: "\(index)", bottom: "ms"), sparklineValues: [0.2, 0.8])
            let image = renderer.image(for: spec)
            #expect(image.isTemplate)
        }
        let cacheBounded = renderer.cache.count == StatusItemGlyphRenderer.maximumCacheCount
        #expect(cacheBounded)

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
        let visibleKey = StatusItemPreferenceKeys.visibleKey(autosaveName: "RelayStatus")
        let positionKey = StatusItemPreferenceKeys.preferredPositionKey(autosaveName: "RelayStatus")
        defaults.set(false, forKey: visibleKey)
        defaults.set(184.5, forKey: positionKey)

        let preserved = StatusItemPreferenceKeys.preservedValues(for: "RelayStatus", in: defaults)
        defaults.set(true, forKey: visibleKey)
        StatusItemPreferenceKeys.restore(preserved, into: defaults)
        let restoredVisibleFalse = defaults.bool(forKey: visibleKey) == false
        let restoredPosition = defaults.double(forKey: positionKey) == 184.5
        #expect(restoredVisibleFalse)
        #expect(restoredPosition)

        let glyph = NSImage(size: NSSize(width: 14, height: 14))
        let automaticItem = HostedMenu.makeMenuItem(title: "Inspect", image: glyph)
        let item = HostedMenu.makeMenuItem(title: "Inspect", image: glyph, preferredImageVisibility: .visible, badge: NSMenuItemBadge(count: 3), keyEquivalent: "i")
        item.isEnabled = true
        let usesSystemVisibility = automaticItem.preferredImageVisibility == .automatic
        let visibilityMatches = item.preferredImageVisibility == .visible
        let imageMatches = item.image === glyph
        let hasBadge = item.badge != nil
        #expect(usesSystemVisibility)
        #expect(visibilityMatches)
        #expect(imageMatches)
        #expect(hasBadge)

        let cache = MenuRowHeightCache<String>()
        let cardRow = HostedMenuCardRow(rootView: HostedMenuCardContent(label: Text("Status"), accessory: EmptyView()))
        let font = NSFont.menuFont(ofSize: 0)
        (0..<140).forEach { index in
            let points = 30 + index % 10
            _ = cache.resolveHeight(for: "body-\(index)", in: cardRow, font: font, width: 280) { CGFloat(points) }
        }
        let cacheAtCapacity = cache.count == MenuRowHeightCache<String>.maximumEntries
        #expect(cacheAtCapacity)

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
        let resolvedSeparately = differentLayoutHeight == 62
        #expect(resolvedSeparately)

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
        let handled = interactiveMenu.performKeyEquivalent(with: keyEvent)
        let handledOnce = handledEvents == 1
        #expect(handled)
        #expect(handledOnce)
    }

    @MainActor @Test func statusItemSessionDisablesAndTearsDownCleanly() {
        let session = StatusItemSession(autosaveName: "WindowingTestDisabledItem") {}
        session.isEnabled = false
        #expect(!session.isEnabled)
        #expect(!session.isPresented)
        session.tearDownSession()
        let visibilityAfterTeardown = session.visibilityState() == .hiddenNoProxy
        #expect(visibilityAfterTeardown)
    }
}
