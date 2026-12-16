internal import AppKit
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct AccessibilitySnapshot: Sendable {
    // --- [TYPES]

    struct Page: Sendable {
        let collection: AccessibilityElement.ID
        let rows: [AccessibilityElement.ID]
    }

    // --- [CONSTANTS]

    private static let levels = (popUps: Set([CGWindowLevelForKey(.modalPanelWindow), CGWindowLevelForKey(.popUpMenuWindow)]), menuBar: CGWindowLevelForKey(.mainMenuWindow))

    // --- [PROPERTIES]

    var elements: [AccessibilityElement]
    var roots: [AccessibilityElement.ID]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: AccessibilityElement.ID?
    var truncated: [AccessibilityElement.ID]
    let bars: OrderedDictionary<AccessibilityElement.ID, NSAccessibility.Attribute>
    var full: Set<AccessibilityElement.ID> = []
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    var page: Page?
    var anchors: [AccessibilityElement.ID: (locator: Locator, parent: Int?, window: CGWindowID?, title: String?)] = [:]

    var coverage: (described: Set<CGWindowID>, hosts: [CGWindowID: AccessibilityElement.ID], drawn: [(window: InstanceState.Window, popUp: Bool)]) {
        let read = Set(elements.map(\.id))
        let cut = Set(truncated)
        let described = Set(elements.filter { element in !cut.contains(element.id) && !element.children.isEmpty && element.children.allSatisfy(read.contains) }.compactMap(\.window))
        let hosts: [CGWindowID: AccessibilityElement.ID] = Dictionary(
            elements.filter { element in element.role == .window || element.role == .menu }.compactMap { element in
                element.window.flatMap { number in described.contains(number) ? nil : (number, element.id) }
            }
        ) { first, _ in first }
        let drawn: [(window: InstanceState.Window, popUp: Bool)] = windows.filter { row in row.onScreen && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil) }.map {
            row in (window: row, popUp: Self.levels.popUps.contains(row.layer))
        }.filter { drawn in drawn.popUp || drawn.window.layer < Self.levels.menuBar }
        return (described, hosts, drawn)
    }
}
