internal import AppKit
internal import CoreGraphics
internal import Foundation
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct AccessibilitySnapshot: Sendable {
    struct Page: Sendable {
        let collection: AccessibilityElement.ID
        let rows: [AccessibilityElement.ID]
    }

    var elements: [AccessibilityElement]
    var roots: [AccessibilityElement.ID]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: AccessibilityElement.ID?
    var truncated: [AccessibilityElement.ID]
    let extras: AccessibilityElement.ID?
    var full: Set<AccessibilityElement.ID> = []
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    var page: Page?

    var described: Set<CGWindowID> {
        let read = Set(elements.map(\.id))
        let cut = Set(truncated)
        return Set(
            elements.compactMap { element in
                guard let number = element.window, !cut.contains(element.id) else { return nil }
                let hasDescendant = !element.children.isEmpty && element.children.allSatisfy { child in read.contains(child) }
                return hasDescendant ? number : nil
            })
    }

    func opaqueContainers(excluding described: Set<CGWindowID>) -> [CGWindowID: AccessibilityElement.ID] {
        let pairs = elements.compactMap { element -> (CGWindowID, AccessibilityElement.ID)? in
            guard let number = element.window, !described.contains(number), element.role == .window || element.role == .menu else { return nil }
            return (number, element.id)
        }
        return Dictionary(pairs) { first, _ in first }
    }

    func undescribed(excluding described: Set<CGWindowID>, opaque: [CGWindowID: AccessibilityElement.ID]) -> [InstanceState.Window] {
        let mainMenuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        let popUpMenuLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return windows.filter { row in
            row.onScreen && !described.contains(row.number) && (row.container == nil || opaque[row.number] != nil) && (row.layer < mainMenuLevel || row.layer == popUpMenuLevel)
        }
    }

    static func isPopUpLevel(_ layer: CGWindowLevel) -> Bool { layer == CGWindowLevelForKey(.modalPanelWindow) || layer == CGWindowLevelForKey(.popUpMenuWindow) }

    var popUpWindows: [InstanceState.Window] {
        let described: Set<CGWindowID> = self.described
        return undescribed(excluding: described, opaque: opaqueContainers(excluding: described)).filter { row in Self.isPopUpLevel(row.layer) }
    }
}
