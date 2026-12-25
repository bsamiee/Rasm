public import AppKit
public import Desktop
internal import MemberwiseInit
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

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
    public var floatingGap: CGFloat = 8
    package private(set) var displayID: CGDirectDisplayID?
    package private(set) var clearance: MenuBarClearance?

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
        self.backingScaleFactor = backingScaleFactor.positiveFinite ?? Self.defaultBackingScale
    }

    public var hasHardwareNotch: Bool { notchWidth > 0 && notchHeight > 0 }

    @MainActor public static func resolve(for screen: NSScreen, expandedSize: CGSize = Self.defaultExpandedSize, clearance: MenuBarClearance? = nil) -> Self {
        let (frame, id) = (screen.frame, screen.cgDirectDisplayID)
        let available = clearance.flatMap { $0.displayID.rawValue == id ? $0 : nil }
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
        let occupied = available.map { sample in (left: max(frame.minX, sample.leftOccupiedMaxX), right: min(frame.maxX, sample.rightOccupiedMinX)) } ?? (left: frame.minX, right: frame.maxX)
        let leftWing = occupied.left <= leftEdge && occupied.right >= leftEdge ? leftEdge - occupied.left : 0
        let rightWing = occupied.left <= rightEdge && occupied.right >= rightEdge ? occupied.right - rightEdge : 0
        var geometry = Self(
            displayUUID: screen.display()?.uuid, screenFrame: frame, notchWidth: rightEdge - leftEdge, notchHeight: notchHeight, menuBarHeight: barHeight, leftWingWidth: leftWing,
            rightWingWidth: rightWing, expandedSize: expandedSize, notchCenterX: (leftEdge + rightEdge) * 0.5, backingScaleFactor: screen.backingScaleFactor)
        geometry.displayID = id
        geometry.clearance = available
        return geometry
    }

    public func collapsedFrame(backingScaleFactor: CGFloat? = nil) -> CGRect {
        let width = hasHardwareNotch ? notchWidth : min(expandedSize.width, max(Self.collapsedFallbackMinimumWidth, expandedSize.width * Self.collapsedFallbackWidthFraction))
        return frame(width: width, height: max(notchHeight, menuBarHeight).rounded(.up), scale: backingScaleFactor ?? self.backingScaleFactor)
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
        let top = hasHardwareNotch ? screenFrame.maxY : screenFrame.maxY - menuBarHeight - floatingGap
        let rect = CGRect(x: notchCenterX - width * 0.5, y: top - height, width: width, height: height)
        return rect.clamped(to: screenFrame).pixelAligned(scale: scale)
    }
}

public enum PanelPlacement: Equatable, Sendable {
    @MemberwiseInit(.public) public struct StatusAnchor: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let centerX: CGFloat
        public let bottomY: CGFloat
    }

    case screen(UnitPoint = .center, inset: CGSize = .zero, displayID: CGDirectDisplayID? = nil)
    case cursor(at: CGPoint? = nil, offset: CGSize = .zero)
    case anchored(rect: CGRect, edge: Edge = .bottom, alignment: UnitPoint = .center, margin: CGFloat = Self.defaultAnchorMargin, flipIfOverflow: Bool = true)
    case notch(geometry: NotchGeometry, bleed: CGFloat = 0)
    case frame(CGRect)

    public static let defaultAnchorMargin: CGFloat = 6
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Edge {
    fileprivate var opposite: Self {
        switch self {
        case .bottom: .top
        case .top: .bottom
        case .leading: .trailing
        case .trailing: .leading
        }
    }

    fileprivate func physical(in direction: LayoutDirection) -> Self {
        switch (self, direction) {
        case (.leading, .rightToLeft): .trailing
        case (.trailing, .rightToLeft): .leading
        default: self
        }
    }

    fileprivate func candidateFrame(anchorRect: CGRect, size: CGSize, alignment: UnitPoint, margin: CGFloat) -> CGRect {
        let x = anchorRect.minX + (anchorRect.width - size.width) * alignment.x
        let y = anchorRect.minY + (anchorRect.height - size.height) * (1 - alignment.y)
        return switch self {
        case .bottom: CGRect(x: x, y: anchorRect.minY - margin - size.height, width: size.width, height: size.height)
        case .top: CGRect(x: x, y: anchorRect.maxY + margin, width: size.width, height: size.height)
        case .leading: CGRect(x: anchorRect.minX - margin - size.width, y: y, width: size.width, height: size.height)
        case .trailing: CGRect(x: anchorRect.maxX + margin, y: y, width: size.width, height: size.height)
        }
    }

    fileprivate func overflow(of frame: CGRect, beyond bounds: CGRect) -> CGFloat {
        let distance =
            switch self {
            case .bottom: bounds.minY - frame.minY
            case .top: frame.maxY - bounds.maxY
            case .leading: bounds.minX - frame.minX
            case .trailing: frame.maxX - bounds.maxX
            }
        return max(0, distance)
    }

    fileprivate func space(beyond anchor: CGRect, margin: CGFloat, within bounds: CGRect) -> CGSize {
        switch self {
        case .bottom: CGSize(width: bounds.width, height: min(bounds.height, max(0, anchor.minY - margin - bounds.minY)))
        case .top: CGSize(width: bounds.width, height: min(bounds.height, max(0, bounds.maxY - anchor.maxY - margin)))
        case .leading: CGSize(width: min(bounds.width, max(0, anchor.minX - margin - bounds.minX)), height: bounds.height)
        case .trailing: CGSize(width: min(bounds.width, max(0, bounds.maxX - anchor.maxX - margin)), height: bounds.height)
        }
    }
}

@MainActor package enum PanelPlacementResolver {
    struct Fitting {
        let availableSize: CGSize?
        let frame: (CGSize) -> CGRect
    }

    // --- [STATUS_ITEMS]

    static func statusScreen(at point: CGPoint) -> NSScreen? { NSScreen.screens.first { statusBand(of: $0).includes(point) } }

    static func below(_ control: NSControl?, retaining anchor: inout PanelPlacement.StatusAnchor?, pressedAt point: CGPoint? = nil) -> Fitting? {
        let screens = NSScreen.screens
        let pointer = point.flatMap { point in statusScreen(at: point).map { (screen: $0, point: point) } }
        let savedScreen = anchor.flatMap { saved in screens.first { $0.cgDirectDisplayID == saved.displayID } }
        let pinnedScreen = pointer?.screen ?? savedScreen
        let button = visibleStatusButton(control, in: screens)
        let current = button.flatMap { button -> (NSScreen, PanelPlacement.StatusAnchor)? in
            let sameDisplay = pinnedScreen.map { $0.cgDirectDisplayID == button.screen.cgDirectDisplayID } ?? true
            let matchesClick = pointer.map { button.bounds.insetBy(dx: -1, dy: -1).contains($0.point) } ?? true
            return sameDisplay && matchesClick
                ? button.screen.cgDirectDisplayID.map { (button.screen, PanelPlacement.StatusAnchor(displayID: $0, centerX: button.bounds.midX, bottomY: button.bounds.minY)) } : nil
        }
        let clicked = pointer.flatMap { click in
            click.screen.cgDirectDisplayID.map { id -> PanelPlacement.StatusAnchor in
                let mirrored = button.map { (center: click.screen.frame.maxX - ($0.screen.frame.maxX - $0.bounds.midX), reach: $0.bounds.width * 0.5) }
                let center = mirrored.flatMap { abs($0.center - click.point.x) <= $0.reach ? $0.center : nil }
                return PanelPlacement.StatusAnchor(displayID: id, centerX: center ?? click.point.x, bottomY: click.screen.visibleFrame.maxY)
            }
        }
        anchor = current?.1 ?? clicked ?? (savedScreen == nil ? nil : anchor)
        let screen = pinnedScreen ?? current?.0 ?? NSScreen.main ?? screens.first
        return screen.map { display in
            let usableAnchor = anchor.flatMap { saved in statusBand(of: display).includes(CGPoint(x: saved.centerX, y: saved.bottomY)) ? saved : nil }
            let visible = display.visibleFrame
            let top = min(visible.maxY, (usableAnchor?.bottomY ?? visible.maxY) - PanelPlacement.defaultAnchorMargin)
            let bounds = top > visible.minY ? CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: top - visible.minY) : visible
            let point = CGPoint(x: usableAnchor?.centerX ?? bounds.maxX, y: bounds.maxY)
            let alignment = CGPoint(x: usableAnchor == nil ? 1 : 0.5, y: 1)
            return fitting(in: bounds, scale: display.backingScaleFactor) { alignedFrame(size: $0, anchorPoint: point, alignment: alignment) }
        }
    }

    private static func visibleStatusButton(_ control: NSControl?, in screens: [NSScreen]) -> (screen: NSScreen, bounds: NSRect)? {
        control.flatMap { button in
            (unsafe button.window).flatMap { window -> (NSScreen, NSRect)? in
                let bounds = window.convertToScreen(button.convert(button.bounds, to: nil))
                let screen = window.screen.flatMap { screen in screen.frame.intersects(bounds) ? screen : nil } ?? targetScreen(for: bounds, in: screens, fallback: nil)
                return screen.flatMap { screen in
                    switch bounds {
                    case let rect
                    where rect.isFiniteNonEmpty && min(rect.width, rect.height) * screen.backingScaleFactor > 1 && screen.frame.intersects(rect)
                        && statusBand(of: screen).includes(CGPoint(x: rect.midX, y: rect.minY)):
                        (screen, rect)
                    default: nil
                    }
                }
            }
        }
    }

    static func statusBand(of screen: NSScreen) -> CGRect {
        let frame = screen.frame
        let height = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        return CGRect(x: frame.minX, y: frame.maxY - height - PanelPlacement.defaultAnchorMargin, width: frame.width, height: height + PanelPlacement.defaultAnchorMargin)
    }

    // --- [PLACEMENT]

    static func fitting(_ placement: PanelPlacement, referenceScreen: NSScreen?, direction: LayoutDirection, constrained: Bool, offscreen: WindowState?) -> Fitting? {
        let screen = offscreen == nil ? screen(for: placement, referenceScreen: referenceScreen) : nil
        let bounds = offscreen?.screenVisibleFrame ?? screen?.visibleFrame ?? .zero
        let scale = offscreen?.backingScaleFactor ?? screen?.backingScaleFactor ?? 1
        let limit = constrained ? bounds : nil
        let point: CGPoint
        let alignment: CGPoint
        let fittingBounds: CGRect?
        switch placement {
        case .frame(let rect): return rect.isFiniteNonEmpty ? Fitting(availableSize: rect.size) { _ in rect.pixelAligned(scale: scale) } : nil

        case .notch: return nil
        case _ where !bounds.isFiniteNonEmpty: return nil

        case .screen(let unit, let inset, _):
            let x = direction == .rightToLeft ? 1 - unit.x : unit.x
            let top = min(bounds.maxY, screen.flatMap { unit.y == 0 ? statusBand(of: $0).minY + PanelPlacement.defaultAnchorMargin : nil } ?? bounds.maxY)
            point = CGPoint(x: bounds.minX + x * bounds.width + inset.width * (1 - 2 * x), y: top - unit.y * bounds.height - inset.height * (1 - 2 * unit.y))
            alignment = CGPoint(x: x, y: 1 - unit.y)
            fittingBounds = limit.map { insetBounds($0, from: point, alignedAt: alignment) }

        case .cursor(nil, _): return nil
        case .cursor(let pointer?, let offset):
            point = CGPoint(x: pointer.x + offset.width, y: pointer.y + offset.height)
            alignment = CGPoint(x: 0.5, y: 1)
            fittingBounds = limit

        case .anchored(let anchorRect, let edge, let stated, let margin, let flipIfOverflow):
            let alignment = UnitPoint(x: direction == .rightToLeft ? 1 - stated.x : stated.x, y: stated.y)
            let edge = edge.physical(in: direction)
            let available = limit.map { bounds in
                let preferred = edge.space(beyond: anchorRect, margin: margin, within: bounds)
                let alternate = flipIfOverflow ? edge.opposite.space(beyond: anchorRect, margin: margin, within: bounds) : preferred
                let size = CGSize(width: max(preferred.width, alternate.width), height: max(preferred.height, alternate.height))
                return size.isPositiveFinite ? size : bounds.size
            }
            return Fitting(availableSize: available) { size in
                resolveAnchored(anchorRect: anchorRect, size: size, edge: edge, alignment: alignment, margin: margin, flipIfOverflow: flipIfOverflow, visibleBounds: bounds, constrained: constrained)
                    .pixelAligned(scale: scale)
            }
        }
        return fitting(in: fittingBounds, scale: scale) { alignedFrame(size: $0, anchorPoint: point, alignment: alignment) }
    }

    static func resolveAnchored(
        anchorRect: CGRect, size: CGSize, edge: Edge, alignment: UnitPoint = .center, margin: CGFloat, flipIfOverflow: Bool, visibleBounds: CGRect, constrained: Bool = true
    ) -> CGRect {
        let primary = edge.candidateFrame(anchorRect: anchorRect, size: size, alignment: alignment, margin: margin)
        let alternate = edge.opposite.candidateFrame(anchorRect: anchorRect, size: size, alignment: alignment, margin: margin)
        let frame = flipIfOverflow && edge.opposite.overflow(of: alternate, beyond: visibleBounds) < edge.overflow(of: primary, beyond: visibleBounds) ? alternate : primary
        return constrained ? frame.clamped(to: visibleBounds) : frame
    }

    private static func insetBounds(_ bounds: CGRect, from point: CGPoint, alignedAt alignment: CGPoint) -> CGRect {
        let minX = alignment.x == 0 ? max(bounds.minX, point.x) : bounds.minX
        let maxX = alignment.x == 1 ? min(bounds.maxX, point.x) : bounds.maxX
        let minY = alignment.y == 0 ? max(bounds.minY, point.y) : bounds.minY
        let maxY = alignment.y == 1 ? min(bounds.maxY, point.y) : bounds.maxY
        return maxX > minX && maxY > minY ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) : bounds
    }

    static func detached(_ frame: CGRect, availableSize: CGSize?, offscreen: WindowState?) -> Fitting {
        let screen = offscreen == nil ? targetScreen(for: frame, in: NSScreen.screens, fallback: nil) : nil
        let visible = offscreen?.screenVisibleFrame ?? screen?.visibleFrame ?? frame
        let scale = offscreen?.backingScaleFactor ?? screen?.backingScaleFactor ?? 1
        let bounds = (offscreen?.screenFrame ?? screen?.frame)?.intersects(frame) == true ? visible.union(frame) : visible
        let limit = availableSize.map { size in CGSize(width: min(size.width, visible.width), height: min(size.height, visible.height)) } ?? visible.size
        return Fitting(availableSize: limit) { size in CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height).clamped(to: bounds).pixelAligned(scale: scale) }
    }

    private static func fitting(in bounds: CGRect?, scale: CGFloat, candidate: @escaping (CGSize) -> CGRect) -> Fitting {
        Fitting(availableSize: bounds?.size) { size in
            let frame = candidate(size)
            return (bounds.map { frame.clamped(to: $0) } ?? frame).pixelAligned(scale: scale)
        }
    }

    private static func alignedFrame(size: CGSize, anchorPoint: CGPoint, alignment: CGPoint) -> CGRect {
        CGRect(x: anchorPoint.x - size.width * alignment.x, y: anchorPoint.y - size.height * alignment.y, width: size.width, height: size.height)
    }

    // --- [SCREENS]

    private static func screen(for placement: PanelPlacement, referenceScreen: NSScreen?) -> NSScreen? {
        let screens = NSScreen.screens
        return switch placement {
        case .frame(let rect), .anchored(let rect, _, _, _, _): targetScreen(for: rect, in: screens, fallback: referenceScreen)
        case .cursor(let point, _): point.flatMap { pointer in screens.first { $0.frame.contains(pointer) } } ?? matchedScreen(uuid: nil, displayID: nil, in: screens, fallback: referenceScreen)
        case .screen(_, _, let id): matchedScreen(uuid: nil, displayID: id, in: screens, fallback: referenceScreen)
        case .notch: nil
        }
    }

    private static func targetScreen(for rect: CGRect, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let best = screens.compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
            let overlap = rect.intersection(screen.frame)
            return overlap.isNull || overlap.isEmpty ? nil : (screen, overlap.width * overlap.height)
        }.max { lhs, rhs in lhs.area < rhs.area }
        return best?.screen ?? screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) } ?? matchedScreen(uuid: nil, displayID: nil, in: screens, fallback: fallback)
    }

    internal static func matchedScreen(uuid: UUID?, displayID: CGDirectDisplayID?, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let requested: NSScreen? =
            switch uuid {
            case let uuid?: screens.first { $0.display()?.uuid == uuid }
            case nil: displayID.flatMap { target in screens.first { $0.cgDirectDisplayID == target } }
            }
        return requested ?? fallback.flatMap { previous in
            let id = previous.cgDirectDisplayID
            return screens.first { $0 === previous || (id != nil && $0.cgDirectDisplayID == id) }
        } ?? NSScreen.main ?? screens.first
    }
}
