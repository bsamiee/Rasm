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

    struct Anchor: Sendable {
        let locator: Locator
        let parent: Int?
        let window: CGWindowID?
        let title: String?
    }

    // --- [CONSTANTS]

    private static let hostRoles: Set<NSAccessibility.Role> = [.window, .sheet, .popover, .drawer, .menu]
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
    var listedWindows: Set<AccessibilityElement.ID>?
    var full: Set<AccessibilityElement.ID> = []
    var headers: Set<AccessibilityElement.ID> = []
    var prioritized = false
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    var page: Page?
    var anchors: [AccessibilityElement.ID: Anchor] = [:]

    consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    func window(of element: AccessibilityElement, within tolerance: CGFloat) -> CGWindowID? {
        let measured =
            element.role.map(Self.hostRoles.contains) == true
            ? element.frame.flatMap { frame in
                windows.first { row in
                    row.onScreen && abs(row.frame.minX - frame.minX) <= tolerance && abs(row.frame.minY - frame.minY) <= tolerance && abs(row.frame.width - frame.width) <= tolerance
                        && abs(row.frame.height - frame.height) <= tolerance
                }?.number
            } : nil
        return switch element.role {
        case .sheet, .popover, .drawer, .menu: measured ?? element.window
        default: element.window ?? measured
        }
    }

    func coverage(within tolerance: CGFloat) -> (described: Set<CGWindowID>, hosts: [CGWindowID: AccessibilityElement.ID], drawn: [(window: InstanceState.Window, popUp: Bool)]) {
        let read = Set(elements.map(\.id))
        let cut = Set(truncated)
        let described = Set(
            elements.filter { element in !element.children.isEmpty && (cut.contains(element.id) || element.children.contains(where: read.contains)) }.compactMap { element in
                window(of: element, within: tolerance)
            })
        let hosts: [CGWindowID: AccessibilityElement.ID] = Dictionary(
            elements.filter { element in !headers.contains(element.id) && element.role.map(Self.hostRoles.contains) == true }.compactMap { element in
                window(of: element, within: tolerance).flatMap { number in described.contains(number) ? nil : (number, element.id) }
            }
        ) { first, _ in first }
        let drawn: [(window: InstanceState.Window, popUp: Bool)] = windows.filter { row in row.onScreen && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil) }.map {
            row in (window: row, popUp: Self.levels.popUps.contains(row.layer))
        }.filter { drawn in drawn.popUp || drawn.window.layer < Self.levels.menuBar }
        return (described, hosts, drawn)
    }
}
