public import AppKit
public import Desktop
internal import Encoding
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Edge {
    fileprivate var opposite: Self {
        switch self {
        case .bottom: .top
        case .top: .bottom
        case .leading: .trailing
        case .trailing: .leading
        }
    }

    fileprivate func candidateFrame(anchorRect: CGRect, size: CGSize, margin: CGFloat) -> CGRect {
        switch self {
        case .bottom: CGRect(x: anchorRect.midX - size.width * 0.5, y: anchorRect.minY - margin - size.height, width: size.width, height: size.height)
        case .top: CGRect(x: anchorRect.midX - size.width * 0.5, y: anchorRect.maxY + margin, width: size.width, height: size.height)
        case .leading: CGRect(x: anchorRect.minX - margin - size.width, y: anchorRect.midY - size.height * 0.5, width: size.width, height: size.height)
        case .trailing: CGRect(x: anchorRect.maxX + margin, y: anchorRect.midY - size.height * 0.5, width: size.width, height: size.height)
        }
    }

    fileprivate func overflows(_ frame: CGRect, beyond bounds: CGRect) -> Bool {
        switch self {
        case .bottom: frame.minY < bounds.minY
        case .top: frame.maxY > bounds.maxY
        case .leading: frame.minX < bounds.minX
        case .trailing: frame.maxX > bounds.maxX
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct NotchGeometry: Equatable, Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    public static let defaultExpandedSize = CGSize(width: 420, height: 180)
    public static let defaultBackingScale: CGFloat = 2
    private static let collapsedFallbackMinimumWidth: CGFloat = 180
    private static let collapsedFallbackWidthFraction: CGFloat = 0.45

    public let displayUUID: UUID?
    public let screenFrame: CGRect
    public let notchWidth: CGFloat
    public let notchHeight: CGFloat
    public let menuBarHeight: CGFloat
    public let leftWingWidth: CGFloat
    public let rightWingWidth: CGFloat
    public let notchCenterX: CGFloat
    public let backingScaleFactor: CGFloat
    public private(set) var expandedSize: CGSize
    package private(set) var displayID: CGDirectDisplayID?
    package private(set) var clearance: MenuBarClearance?

    public var hasHardwareNotch: Bool { notchWidth > 0 && notchHeight > 0 }

    public init(
        displayUUID: UUID? = nil, screenFrame: CGRect = .zero, notchWidth: CGFloat = 0, notchHeight: CGFloat = 0, menuBarHeight: CGFloat = Self.defaultMenuBarHeight, leftWingWidth: CGFloat = 0,
        rightWingWidth: CGFloat = 0, expandedSize: CGSize = Self.defaultExpandedSize, notchCenterX: CGFloat? = nil, backingScaleFactor: CGFloat = Self.defaultBackingScale
    ) {
        self.displayUUID = displayUUID
        self.screenFrame = screenFrame
        self.notchWidth = max(0, notchWidth)
        self.notchHeight = max(0, notchHeight)
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftWingWidth = max(0, leftWingWidth)
        self.rightWingWidth = max(0, rightWingWidth)
        self.expandedSize = expandedSize.isPositiveFinite ? expandedSize : Self.defaultExpandedSize
        self.notchCenterX = notchCenterX.flatMap { $0.isFinite ? $0 : nil } ?? screenFrame.midX
        self.backingScaleFactor = backingScaleFactor.isFinite && backingScaleFactor > 0 ? backingScaleFactor : Self.defaultBackingScale
    }

    @MainActor public static func resolve(for screen: NSScreen, expandedSize: CGSize = Self.defaultExpandedSize, clearance: MenuBarClearance? = nil) -> Self {
        let workArea = screen.workArea()
        let (frame, id) = (screen.frame, screen.cgDirectDisplayID)
        let available = clearance.flatMap { $0.displayID == id ? $0 : nil }
        let notchHeight = screen.safeAreaInsets.top
        let barHeight = max(notchHeight, available?.menuBarHeight ?? max(Self.defaultMenuBarHeight, frame.maxY - screen.visibleFrame.maxY))
        let fallbackHalfWidth = min(collapsedFallbackMinimumWidth, frame.width) * 0.5
        let cutout: Range<CGFloat>? =
            switch (notchHeight > 0, screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea) {
            case (false, _, _): nil
            case (true, let left?, let right?) where left.maxX >= frame.minX && right.minX <= frame.maxX && left.maxX < right.minX: left.maxX..<right.minX
            case (true, _, _): (frame.midX - fallbackHalfWidth)..<(frame.midX + fallbackHalfWidth)
            }
        let leftEdge = cutout?.lowerBound ?? frame.midX
        let rightEdge = cutout?.upperBound ?? frame.midX
        let occupied =
            available.map { sample in
                let offset = workArea?.toAppKit.tx ?? 0
                return (left: max(frame.minX, sample.leftOccupiedMaxX + offset), right: min(frame.maxX, sample.rightOccupiedMinX + offset))
            } ?? (left: frame.minX, right: frame.maxX)
        let leftWing = occupied.left <= leftEdge && occupied.right >= leftEdge ? leftEdge - occupied.left : 0
        let rightWing = occupied.left <= rightEdge && occupied.right >= rightEdge ? occupied.right - rightEdge : 0
        var geometry = Self(
            displayUUID: workArea?.uuid, screenFrame: frame, notchWidth: rightEdge - leftEdge, notchHeight: notchHeight, menuBarHeight: barHeight, leftWingWidth: leftWing, rightWingWidth: rightWing,
            expandedSize: expandedSize, notchCenterX: (leftEdge + rightEdge) * 0.5, backingScaleFactor: screen.backingScaleFactor)
        geometry.displayID = id
        geometry.clearance = available
        return geometry
    }

    public func collapsedFrame(backingScaleFactor: CGFloat? = nil) -> CGRect {
        let width = hasHardwareNotch ? notchWidth : min(expandedSize.width, max(Self.collapsedFallbackMinimumWidth, expandedSize.width * Self.collapsedFallbackWidthFraction))
        return frame(width: width, height: max(notchHeight, menuBarHeight), scale: backingScaleFactor ?? self.backingScaleFactor)
    }

    public func expandedFrame(bleed: CGFloat = 0, backingScaleFactor: CGFloat? = nil) -> CGRect {
        let additionalHeight = bleed.isFinite ? bleed : 0
        return frame(width: max(notchWidth, expandedSize.width), height: max(notchHeight, menuBarHeight, expandedSize.height + additionalHeight), scale: backingScaleFactor ?? self.backingScaleFactor)
    }

    package func sized(_ size: CGSize) -> Self {
        var next = self
        next.expandedSize = size.isPositiveFinite ? size : expandedSize
        return next
    }

    private func frame(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGRect {
        let rect = CGRect(x: notchCenterX - width * 0.5, y: screenFrame.maxY - height, width: width, height: height)
        return DisplayFrame.clampedRect(rect, to: screenFrame).pixelAligned(scale: scale)
    }
}

public enum PanelPlacement: Equatable, Sendable {
    public static let defaultAnchorMargin: CGFloat = 6
    public static let defaultEdgeInset: CGFloat = 12
    public static let defaultCornerInset = CGSize(width: 16, height: 16)

    case center(displayID: CGDirectDisplayID? = nil)
    case cursor(offset: CGSize = .zero)
    case anchored(rect: CGRect, edge: Edge = .bottom, margin: CGFloat = Self.defaultAnchorMargin, flipIfOverflow: Bool = true)
    case notch(geometry: NotchGeometry, bleed: CGFloat = 0)
    case screenEdge(edge: Edge, inset: CGFloat = Self.defaultEdgeInset, displayID: CGDirectDisplayID? = nil)
    case corner(horizontal: Edge, vertical: Edge, inset: CGSize = Self.defaultCornerInset, displayID: CGDirectDisplayID? = nil)
    case frame(CGRect)

    public struct StatusAnchor: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let centerX: CGFloat
        public let bottomY: CGFloat

        public init(displayID: CGDirectDisplayID, centerX: CGFloat, bottomY: CGFloat) {
            self.displayID = displayID
            self.centerX = centerX
            self.bottomY = bottomY
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor package enum PanelPlacementResolver {
    private static let fallbackScreenVisibleBounds = NSRect(x: 0, y: 0, width: 1280, height: 800)
    private static let fallbackBackingScale: CGFloat = 2
    private static let minimumAnchorDimension: CGFloat = 1

    private static func visibleStatusButton(_ control: NSControl?, in screens: [NSScreen]) -> (screen: NSScreen, bounds: NSRect)? {
        control.flatMap { button in
            (unsafe button.window).flatMap { window -> (NSScreen, NSRect)? in
                let bounds = window.convertToScreen(button.convert(button.bounds, to: nil))
                let screen = window.screen.flatMap { screen in screen.frame.intersects(bounds) ? screen : nil } ?? targetScreen(for: bounds, in: screens, fallback: nil)
                return screen.flatMap { screen in
                    switch bounds {
                    case let rect
                    where rect.isFiniteNonEmpty && rect.width > minimumAnchorDimension && rect.height > minimumAnchorDimension && screen.frame.intersects(rect)
                        && statusBand(of: screen).contains(CGPoint(x: rect.midX, y: min(rect.midY, screen.frame.maxY))):
                        (screen, rect)
                    default: nil
                    }
                }
            }
        }
    }

    struct StatusPlacement {
        let bounds: CGRect
        let centerX: CGFloat?
        let scale: CGFloat

        func frame(for proposedSize: CGSize) -> CGRect {
            let size = CGSize(width: min(bounds.width, proposedSize.width), height: min(bounds.height, proposedSize.height))
            let x = centerX.map { $0 - size.width * 0.5 } ?? bounds.maxX - size.width
            let frame = CGRect(x: x, y: bounds.maxY - size.height, width: size.width, height: size.height)
            return DisplayFrame.clampedRect(frame, to: bounds).pixelAligned(scale: scale)
        }
    }

    static func below(_ control: NSControl?, fallbackScreen: NSScreen?, retaining anchor: inout PanelPlacement.StatusAnchor?, openingEvent: NSEvent? = nil) -> StatusPlacement {
        let screens = NSScreen.screens
        let pointer = openingEvent.flatMap { event -> (screen: NSScreen, point: CGPoint)? in
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                return screens.first { NotchBehavior.containsInclusiveMaxY(point, in: statusBand(of: $0)) }.map { ($0, point) }
            default: return nil
            }
        }
        let retained = anchor.flatMap { saved in
            screens.first { screen in screen.cgDirectDisplayID == saved.displayID && NotchBehavior.containsInclusiveMaxY(CGPoint(x: saved.centerX, y: saved.bottomY), in: statusBand(of: screen)) }.map
            { ($0, saved) }
        }
        let current: () -> (NSScreen, PanelPlacement.StatusAnchor)? = {
            let button = visibleStatusButton(control, in: screens)
            switch (button, pointer) {
            case (let button?, _) where pointer.map({ button.bounds.insetBy(dx: -1, dy: -1).contains($0.point) }) ?? true:
                return button.screen.cgDirectDisplayID.map { (button.screen, PanelPlacement.StatusAnchor(displayID: $0, centerX: button.bounds.midX, bottomY: button.bounds.minY)) }
            case (_, let pointer?):
                let bottom = pointer.screen.visibleFrame.maxY
                return pointer.screen.cgDirectDisplayID.map { (pointer.screen, PanelPlacement.StatusAnchor(displayID: $0, centerX: pointer.point.x, bottomY: bottom)) }
            case (_, nil): return nil
            }
        }
        let anchored = retained ?? current()
        anchor = anchored?.1
        let screen = anchored?.0 ?? fallbackScreen ?? NSScreen.main
        let metrics = screenMetrics(for: screen)
        let visible = metrics.visibleFrame
        let top = min(visible.maxY, (anchor?.bottomY ?? visible.maxY) - PanelPlacement.defaultAnchorMargin)
        let bounds = top > visible.minY ? CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: top - visible.minY) : visible
        return StatusPlacement(bounds: bounds, centerX: anchor?.centerX, scale: metrics.scale)
    }

    private static func statusBand(of screen: NSScreen) -> CGRect {
        let frame = screen.frame
        let height = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        return CGRect(x: frame.minX, y: frame.maxY - height - PanelPlacement.defaultAnchorMargin, width: frame.width, height: height + PanelPlacement.defaultAnchorMargin)
    }

    static func resolve(_ placement: PanelPlacement, size: CGSize, referenceScreen: NSScreen? = nil) -> CGRect {
        let screens = NSScreen.screens
        switch placement {
        case .frame(let rect):
            let metrics = screenMetrics(for: targetScreen(for: rect, in: screens, fallback: referenceScreen))
            return rect.pixelAligned(scale: metrics.scale)

        case .notch(let geometry, let bleed):
            let screen = matchedScreen(uuid: geometry.displayUUID, displayID: geometry.displayID, in: screens, fallback: referenceScreen)
            let resolvedGeometry = screen.map { target in NotchGeometry.resolve(for: target, expandedSize: size, clearance: geometry.clearance) } ?? geometry.sized(size)
            return resolvedGeometry.expandedFrame(bleed: bleed)

        case .center(let displayID):
            let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
            return alignedFrame(
                size: size, anchorPoint: CGPoint(x: metrics.visibleFrame.midX, y: metrics.visibleFrame.midY), alignment: CGPoint(x: 0.5, y: 0.5), visibleBounds: metrics.visibleFrame,
                scale: metrics.scale)

        case .cursor(let offset):
            let mouseLocation = NSEvent.mouseLocation
            let screen = screens.first { screen in screen.frame.contains(mouseLocation) } ?? referenceScreen ?? NSScreen.main
            let metrics = screenMetrics(for: screen)
            return alignedFrame(
                size: size, anchorPoint: CGPoint(x: mouseLocation.x + offset.width, y: mouseLocation.y + offset.height), alignment: CGPoint(x: 0.5, y: 1), visibleBounds: metrics.visibleFrame,
                scale: metrics.scale)

        case .anchored(let anchorRect, let edge, let margin, let flipIfOverflow):
            let metrics = screenMetrics(for: targetScreen(for: anchorRect, in: screens, fallback: referenceScreen))
            let resolved = resolveAnchored(anchorRect: anchorRect, size: size, edge: edge, margin: margin, flipIfOverflow: flipIfOverflow, visibleBounds: metrics.visibleFrame)
            return resolved.pixelAligned(scale: metrics.scale)

        case .screenEdge(let edge, let inset, let displayID):
            let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
            let bounds = metrics.visibleFrame
            let (point, alignment): (CGPoint, CGPoint) =
                switch edge {
                case .leading: (CGPoint(x: bounds.minX + inset, y: bounds.midY), CGPoint(x: 0, y: 0.5))
                case .trailing: (CGPoint(x: bounds.maxX - inset, y: bounds.midY), CGPoint(x: 1, y: 0.5))
                case .top: (CGPoint(x: bounds.midX, y: bounds.maxY - inset), CGPoint(x: 0.5, y: 1))
                case .bottom: (CGPoint(x: bounds.midX, y: bounds.minY + inset), CGPoint(x: 0.5, y: 0))
                }
            return alignedFrame(size: size, anchorPoint: point, alignment: alignment, visibleBounds: bounds, scale: metrics.scale)

        case .corner(let horizontal, let vertical, let inset, let displayID):
            let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
            let bounds = metrics.visibleFrame
            let (x, alignX): (CGFloat, CGFloat) =
                switch horizontal {
                case .trailing: (bounds.maxX - inset.width, 1)
                case .leading, .top, .bottom: (bounds.minX + inset.width, 0)
                }
            let (y, alignY): (CGFloat, CGFloat) =
                switch vertical {
                case .top: (bounds.maxY - inset.height, 1)
                case .bottom, .leading, .trailing: (bounds.minY + inset.height, 0)
                }
            return alignedFrame(size: size, anchorPoint: CGPoint(x: x, y: y), alignment: CGPoint(x: alignX, y: alignY), visibleBounds: bounds, scale: metrics.scale)
        }
    }

    static func resolveAnchored(anchorRect: CGRect, size: CGSize, edge: Edge, margin: CGFloat, flipIfOverflow: Bool, visibleBounds: CGRect) -> CGRect {
        let primary = edge.candidateFrame(anchorRect: anchorRect, size: size, margin: margin)
        let chosen = flipIfOverflow && edge.overflows(primary, beyond: visibleBounds) ? edge.opposite.candidateFrame(anchorRect: anchorRect, size: size, margin: margin) : primary
        return DisplayFrame.clampedRect(chosen, to: visibleBounds)
    }

    private static func screenMetrics(for screen: NSScreen?) -> (visibleFrame: CGRect, scale: CGFloat) {
        (screen?.visibleFrame ?? fallbackScreenVisibleBounds, screen?.backingScaleFactor ?? fallbackBackingScale)
    }

    private static func alignedFrame(size: CGSize, anchorPoint: CGPoint, alignment: CGPoint, visibleBounds: CGRect, scale: CGFloat) -> CGRect {
        let candidate = CGRect(x: anchorPoint.x - size.width * alignment.x, y: anchorPoint.y - size.height * alignment.y, width: size.width, height: size.height)
        return DisplayFrame.clampedRect(candidate, to: visibleBounds).pixelAligned(scale: scale)
    }

    private static func targetScreen(for rect: CGRect, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let best = screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let overlap = rect.intersection(screen.frame)
            return overlap.isNull || overlap.isEmpty ? nil : (screen, overlap.width * overlap.height)
        }.max { lhs, rhs in lhs.area < rhs.area }
        return best?.screen ?? fallback ?? NSScreen.main
    }

    internal static func matchedScreen(uuid: UUID?, displayID: CGDirectDisplayID?, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let byUUID: NSScreen? = uuid.flatMap { target in screens.first { screen in screen.workArea()?.uuid == target } }
        let byDisplayID: NSScreen? = displayID.flatMap { target in screens.first { screen in screen.cgDirectDisplayID == target } }
        return (uuid == nil ? byDisplayID : byUUID) ?? fallback ?? NSScreen.main ?? screens.first
    }
}
