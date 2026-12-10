import AppKit
import CoreGraphics
import Foundation
import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct AccessibilitySnapshot: Sendable {
    struct Page: Sendable {
        let collection: Int
        let rows: [Int]
    }

    var elements: [Element]
    var roots: [Int]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: Int?
    var truncated: [Int]
    let extras: Int?
    var full: Set<Int> = []
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [Int: [Control.Run]] = [:]
    var page: Page?

    var described: Set<CGWindowID> {
        let read = Set(elements.map(\.id))
        let cut = Set(truncated)
        return Set(
            elements.compactMap { element in
                guard let number = element.window, !cut.contains(element.id) else { return nil }
                let hasDescendant = !element.children.isEmpty && element.children.allSatisfy { child in read.contains(child) }
                return hasDescendant ? number : nil
            }
        )
    }

    var opaqueContainers: [CGWindowID: Int] {
        opaqueContainers(excluding: described)
    }

    func opaqueContainers(excluding described: Set<CGWindowID>) -> [CGWindowID: Int] {
        let pairs = elements.compactMap { element -> (CGWindowID, Int)? in
            guard let number = element.window,
                !described.contains(number),
                element.role == .window || element.role == .menu
            else { return nil }
            return (number, element.id)
        }
        return Dictionary(pairs) { first, _ in first }
    }

    func undescribed(excluding described: Set<CGWindowID>, opaque: [CGWindowID: Int]) -> [InstanceState.Window] {
        let mainMenuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        let popUpMenuLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return windows.filter { row in
            row.onScreen
                && !described.contains(row.number)
                && (row.container == nil || opaque[row.number] != nil)
                && (row.layer < mainMenuLevel || row.layer == popUpMenuLevel)
        }
    }

    static func isPopUpLevel(_ layer: CGWindowLevel) -> Bool {
        layer == CGWindowLevelForKey(.modalPanelWindow) || layer == CGWindowLevelForKey(.popUpMenuWindow)
    }

    var popUpWindows: [InstanceState.Window] {
        let described: Set<CGWindowID> = self.described
        return undescribed(excluding: described, opaque: opaqueContainers(excluding: described)).filter { row in Self.isPopUpLevel(row.layer) }
    }
}
