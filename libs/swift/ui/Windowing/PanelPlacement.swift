public import AppKit
import CoreGraphics
import Host
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PanelPlacement: Sendable {
    // --- [GEOMETRY]

    public let bounds: CGRect
    public let anchor: CGPoint
    public let physicalAlignment: CGPoint

    public init(bounds: CGRect, anchor: CGPoint, layoutDirection: LayoutDirection, alignment: UnitPoint = .center) {
        self.init(bounds: bounds, anchor: anchor, physicalAlignment: Self.resolveAlignment(alignment, in: layoutDirection))
    }

    private init(bounds: CGRect, anchor: CGPoint, physicalAlignment: CGPoint) {
        self.bounds = bounds
        self.anchor = anchor
        self.physicalAlignment = physicalAlignment
    }

    public func frame(fitting size: CGSize) -> CGRect? {
        WindowArrangement.resolve(
            .sized(.points(size), at: .global(anchor), alignment: physicalAlignment),
            in: bounds,
        )?.frame
    }

    private static func resolveAlignment(_ alignment: UnitPoint, in direction: LayoutDirection) -> CGPoint {
        CGPoint(x: direction == .rightToLeft ? 1 - alignment.x : alignment.x, y: 1 - alignment.y)
    }

    // --- [WINDOW_AND_DISPLAY]

    @MainActor
    public init(in screen: NSScreen, alignment: UnitPoint = .center, offset: CGSize = .zero, layoutDirection: LayoutDirection? = nil) {
        let bounds = screen.visibleFrame
        let direction = layoutDirection ?? (NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        let physical = Self.resolveAlignment(alignment, in: direction)
        let anchor = CGPoint(
            x: bounds.minX + bounds.width * physical.x + offset.width,
            y: bounds.minY + bounds.height * physical.y + offset.height,
        )
        self.init(bounds: bounds, anchor: anchor, physicalAlignment: physical)
    }

    @MainActor
    public init?(centeredIn window: NSWindow, offset: CGSize = .zero) {
        guard let screen = window.screen else { return nil }
        let frame = window.frame
        self.init(
            bounds: screen.visibleFrame,
            anchor: CGPoint(x: frame.midX + offset.width, y: frame.midY + offset.height),
            physicalAlignment: CGPoint(x: 0.5, y: 0.5),
        )
    }

    // --- [STATUS_ANCHOR]

    struct StatusAnchor {
        let displayID: CGDirectDisplayID
        let offsetFromTopLeft: CGPoint
    }

    @MainActor
    public static func below(_ statusItem: NSStatusItem, fallback: NSScreen? = nil) -> Self? {
        var anchor: StatusAnchor?
        return below(statusItem.isVisible ? statusItem.button : nil, fallback: fallback, retaining: &anchor)
    }

    @MainActor
    static func below(_ button: NSStatusBarButton?, fallback: NSScreen?, retaining anchor: inout StatusAnchor?) -> Self? {
        let screens = NSScreen.screens
        let anchoredScreen: NSScreen?
        if let (button, window, bounds) = visibleStatusButton(button),
            case let rect = window.convertToScreen(button.convert(bounds, to: nil)),
            let screen = DesktopGeometry.greatestOverlap(with: rect, in: screens, bounds: \.frame), let displayID = screen.cgDirectDisplayID
        {
            let frame = screen.frame
            anchor = StatusAnchor(displayID: displayID, offsetFromTopLeft: CGPoint(x: rect.midX - frame.minX, y: frame.maxY - rect.minY))
            anchoredScreen = screen
        } else if let displayID = anchor?.displayID, let screen = screens.first(where: { screen in screen.cgDirectDisplayID == displayID }) {
            anchoredScreen = screen
        } else {
            anchor = nil
            anchoredScreen = nil
        }
        let selected: NSScreen? =
            if let anchoredScreen { anchoredScreen } else if let previous = attachedScreen(fallback, in: screens) { previous } else if let pointer = pointerScreen(from: screens) { pointer } else {
                attachedScreen(NSScreen.main, in: screens) ?? screens.first
            }
        guard let selected else { return nil }

        let inset: CGFloat = 8
        let visible = selected.visibleFrame
        var bounds = visible.insetBy(dx: min(inset, visible.width / 4), dy: min(inset, visible.height / 4))
        if let anchor {
            let frame = selected.frame
            let top = min(bounds.maxY, frame.maxY - anchor.offsetFromTopLeft.y - 6)
            if top > bounds.minY {
                bounds.size.height = top - bounds.minY
                return Self(
                    bounds: bounds,
                    anchor: CGPoint(x: frame.minX + anchor.offsetFromTopLeft.x, y: top),
                    physicalAlignment: CGPoint(x: 0.5, y: 1),
                )
            }
        }
        let direction = button?.userInterfaceLayoutDirection ?? NSApplication.shared.userInterfaceLayoutDirection
        let rightToLeft = direction == .rightToLeft
        let x = rightToLeft ? bounds.minX : bounds.maxX
        return Self(
            bounds: bounds,
            anchor: CGPoint(x: x, y: bounds.maxY),
            physicalAlignment: CGPoint(x: rightToLeft ? 0 : 1, y: 1),
        )
    }

    @MainActor
    static func visibleStatusButton(_ button: NSStatusBarButton?) -> (button: NSStatusBarButton, window: NSWindow, bounds: CGRect)? {
        guard let button, !button.isHiddenOrHasHiddenAncestor,
            let window = unsafe button.window, window.isVisible
        else { return nil }
        let visibleBounds = button.bounds.intersection(button.visibleRect)
        guard !visibleBounds.isEmpty else { return nil }
        return (button, window, visibleBounds)
    }

    @MainActor
    private static func attachedScreen(_ screen: NSScreen?, in screens: [NSScreen]) -> NSScreen? {
        guard let screen else { return nil }
        let displayID = screen.cgDirectDisplayID
        return screens.first { candidate in
            candidate === screen || (displayID != nil && candidate.cgDirectDisplayID == displayID)
        }
    }

    @MainActor
    private static func pointerScreen(from screens: [NSScreen]) -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return screens.first { screen in screen.frame.contains(pointer) }
    }
}
