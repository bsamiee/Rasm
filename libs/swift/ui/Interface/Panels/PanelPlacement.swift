public import AppKit
public import Desktop
internal import MemberwiseInit
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum PanelPlacement: Equatable, Sendable {
    @MemberwiseInit(.public) public struct StatusAnchor: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let centerFromRight: CGFloat
        public let bottomFromTop: CGFloat

        func point(in frame: CGRect, within band: CGRect) -> CGPoint? {
            let point = CGPoint(x: frame.maxX - centerFromRight, y: frame.maxY - bottomFromTop)
            return band.includes(point) ? point : nil
        }
    }

    case screen(UnitPoint = .center, inset: CGSize = .zero, displayID: CGDirectDisplayID? = nil)
    case cursor(at: CGPoint? = nil, offset: CGSize = .zero)
    case anchored(rect: CGRect, edge: Edge = .bottom, alignment: UnitPoint = .center, margin: CGFloat = Self.defaultAnchorMargin, flipIfOverflow: Bool = true)
    case beside(NSView, edge: Edge = .bottom, alignment: UnitPoint = .center, margin: CGFloat = Self.defaultAnchorMargin, flipIfOverflow: Bool = true)
    case notch(on: DisplayChoice = .notched, bleed: CGFloat = 0)
    case frame(CGRect)

    public static let defaultAnchorMargin: CGFloat = 6

    var edge: UnitPoint {
        switch self {
        case .screen(let point, _, _): point
        case .anchored(_, .top, _, _, _), .beside(_, .top, _, _, _): .bottom
        case .anchored, .beside, .cursor, .notch, .frame: .top
        }
    }
}

extension PanelPlacement.StatusAnchor {
    @MainActor fileprivate static func under(_ point: CGPoint, on screen: NSScreen) -> Self? {
        screen.cgDirectDisplayID.map { Self(displayID: $0, centerFromRight: screen.frame.maxX - point.x, bottomFromTop: screen.frame.maxY - point.y) }
    }
}

public struct NotchGeometry: Equatable, Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    public static let defaultExpandedSize = CGSize(width: 320, height: 144)
    public static let defaultBackingScale: CGFloat = 2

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
    public var collapsedWidth: CGFloat?
    public var floatingGap: CGFloat = SurfaceStyle.Notch().floatingGap

    public init(
        displayUUID: UUID? = nil, screenFrame: CGRect = .zero, notchWidth: CGFloat = 0, notchHeight: CGFloat = 0, menuBarHeight: CGFloat = Self.defaultMenuBarHeight, leftWingWidth: CGFloat = 0,
        rightWingWidth: CGFloat = 0, expandedSize: CGSize = Self.defaultExpandedSize, notchCenterX: CGFloat? = nil, backingScaleFactor: CGFloat = Self.defaultBackingScale,
        collapsedWidth: CGFloat? = nil
    ) {
        self.collapsedWidth = collapsedWidth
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
        let (frame, id) = (screen.frame, screen.displayID)
        let available = clearance.flatMap { sample in id.flatMap { id in sample.translated(to: frame, on: id) } }
        let notchHeight = screen.safeAreaInsets.top
        let barHeight = max(notchHeight, available?.menuBarHeight ?? screen.menuBarHeight)
        let fallbackHalfWidth = min((expandedSize.width.positiveFinite ?? Self.defaultExpandedSize.width) * 0.5, frame.width) * 0.5
        let cutout: Range<CGFloat>? =
            switch (notchHeight > 0, screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea, available?.notch) {
            case (false, _, _, _): nil
            case (true, let left?, let right?, _) where left.maxX >= frame.minX && right.minX <= frame.maxX && left.maxX < right.minX: left.maxX..<right.minX
            case (true, _, _, let notch?) where !notch.isEmpty && notch.lowerBound >= frame.minX && notch.upperBound <= frame.maxX: CGFloat(notch.lowerBound)..<CGFloat(notch.upperBound)
            case (true, _, _, _): (frame.midX - fallbackHalfWidth)..<(frame.midX + fallbackHalfWidth)
            }
        let leftEdge = cutout?.lowerBound ?? frame.midX
        let rightEdge = cutout?.upperBound ?? frame.midX
        let occupied = available.map { sample in (left: max(frame.minX, sample.leftOccupiedMaxX), right: min(frame.maxX, sample.rightOccupiedMinX)) } ?? (left: frame.minX, right: frame.maxX)
        let leftWing = occupied.left <= leftEdge && occupied.right >= leftEdge ? leftEdge - occupied.left : 0
        let rightWing = occupied.left <= rightEdge && occupied.right >= rightEdge ? occupied.right - rightEdge : 0
        return Self(
            displayUUID: id?.uuid, screenFrame: frame, notchWidth: rightEdge - leftEdge, notchHeight: notchHeight, menuBarHeight: barHeight, leftWingWidth: leftWing, rightWingWidth: rightWing,
            expandedSize: expandedSize, notchCenterX: (leftEdge + rightEdge) * 0.5, backingScaleFactor: screen.backingScaleFactor)
    }

    public func collapsedFrame(backingScaleFactor: CGFloat? = nil) -> CGRect {
        let width = hasHardwareNotch ? notchWidth : min(expandedSize.width, collapsedWidth?.positiveFinite ?? expandedSize.width * 0.5)
        return frame(width: width, height: max(notchHeight, menuBarHeight).rounded(.up), scale: backingScaleFactor ?? self.backingScaleFactor)
    }

    public func expandedFrame(bleed: CGFloat = 0, backingScaleFactor: CGFloat? = nil) -> CGRect {
        let additionalHeight = bleed.isFinite ? bleed : 0
        return frame(width: max(notchWidth, expandedSize.width), height: max(notchHeight, menuBarHeight, expandedSize.height + additionalHeight), scale: backingScaleFactor ?? self.backingScaleFactor)
    }

    func sized(_ size: CGSize) -> Self {
        var next = self
        next.expandedSize = size.isPositiveFinite ? size : expandedSize
        return next
    }

    func hanging(from minX: CGFloat, to maxX: CGFloat, height: CGFloat, scale: CGFloat? = nil) -> CGRect {
        let top = hasHardwareNotch ? screenFrame.maxY : screenFrame.maxY - menuBarHeight - floatingGap
        return CGRect(x: minX, y: top - height, width: maxX - minX, height: height).clamped(to: screenFrame).pixelAligned(scale: scale ?? backingScaleFactor)
    }

    private func frame(width: CGFloat, height: CGFloat, scale: CGFloat) -> CGRect { hanging(from: notchCenterX - width * 0.5, to: notchCenterX + width * 0.5, height: height, scale: scale) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor enum PanelPlacementResolver {
    struct Fitting {
        let availableSize: CGSize?
        let frame: (CGSize) -> CGRect
    }

    // --- [STATUS_ITEMS]

    static func below(_ control: NSControl?, retaining anchor: inout PanelPlacement.StatusAnchor?, pressedAt point: CGPoint? = nil, margin: CGFloat) -> Fitting? {
        let screens = NSScreen.screens
        let press = point.flatMap { point in screens.first { statusBand(of: $0).includes(point) }.map { (screen: $0, point: point) } }
        let saved = anchor.flatMap { saved in screens.first { $0.cgDirectDisplayID == saved.displayID } }
        let expected = press?.screen ?? saved
        let button = visibleStatusButton(control, in: screens)
        let matching = button.flatMap { button in
            let isOnDisplay = expected.map { $0.cgDirectDisplayID == button.screen.cgDirectDisplayID } ?? true
            return isOnDisplay && (press.map { button.bounds.includes($0.point) } ?? true) ? button : nil
        }
        let pressed = press.flatMap { press in
            let mirrored = button.map { button in (center: press.screen.frame.maxX - (button.screen.frame.maxX - button.bounds.midX), reach: button.bounds.width * 0.5) }
            let center = mirrored.flatMap { abs($0.center - press.point.x) <= $0.reach ? $0.center : nil } ?? press.point.x
            return PanelPlacement.StatusAnchor.under(CGPoint(x: center, y: statusBand(of: press.screen).minY), on: press.screen)
        }
        anchor = matching.flatMap { PanelPlacement.StatusAnchor.under(CGPoint(x: $0.bounds.midX, y: $0.bounds.minY), on: $0.screen) } ?? pressed ?? (saved == nil ? nil : anchor)
        return (expected ?? matching?.screen ?? NSScreen.main ?? screens.first).map { [anchor] display in
            let band = statusBand(of: display)
            let hang = anchor.flatMap { $0.displayID == display.cgDirectDisplayID ? $0.point(in: display.frame, within: band) : nil }
            let visible = display.visibleFrame
            let top = min(visible.maxY, (hang?.y ?? band.minY) - (margin.isFinite ? margin : 0))
            let bounds = top > visible.minY ? CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: top - visible.minY) : visible
            let point = CGPoint(x: hang?.x ?? bounds.maxX, y: bounds.maxY)
            return fitting(in: bounds, scale: display.backingScaleFactor) { alignedFrame(size: $0, anchorPoint: point, alignment: CGPoint(x: hang == nil ? 1 : 0.5, y: 1)) }
        }
    }

    static func statusBand(of screen: NSScreen) -> CGRect {
        let frame = screen.frame
        let height = screen.menuBarHeight
        return CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
    }

    private static func visibleStatusButton(_ control: NSControl?, in screens: [NSScreen]) -> (screen: NSScreen, bounds: NSRect)? {
        control.flatMap { button in
            (unsafe button.window).flatMap { window -> (NSScreen, NSRect)? in
                let bounds = window.convertToScreen(button.convert(button.bounds, to: nil))
                let screen = window.screen.flatMap { screen in screen.frame.intersects(bounds) ? screen : nil } ?? targetScreen(for: bounds, in: screens, fallback: nil)
                return screen.flatMap { screen in
                    bounds.isFiniteNonEmpty && min(bounds.width, bounds.height) * screen.backingScaleFactor > 1 && screen.frame.intersects(bounds)
                        && statusBand(of: screen).includes(CGPoint(x: bounds.midX, y: bounds.minY)) ? (screen, bounds) : nil
                }
            }
        }
    }

    // --- [PLACEMENT]

    static func fitting(_ placement: PanelPlacement, referenceScreen: NSScreen?, direction: LayoutDirection, constrained: Bool, offscreen: WindowState?, cascade: CGFloat = 0) -> Fitting? {
        let screen = offscreen == nil ? screen(for: placement, referenceScreen: referenceScreen) : nil
        let bounds = offscreen?.screenVisibleFrame ?? screen?.visibleFrame ?? .zero
        let scale = offscreen?.backingScaleFactor ?? screen?.backingScaleFactor ?? 1
        let limit = constrained ? bounds : nil
        let step = cascade.isFinite ? cascade : 0
        let advance = Edge.trailing.physical(in: direction).outwardNormal.dx * step
        switch placement {
        case .frame(let rect) where rect.isFiniteNonEmpty:
            let offset = rect.offsetBy(dx: step, dy: -step)
            let frame = step != 0 && constrained && bounds.isFiniteNonEmpty ? offset.clamped(to: bounds) : offset
            return Fitting(availableSize: frame.size) { _ in frame.pixelAligned(scale: scale) }
        case .frame, .notch, .beside: return nil
        case _ where !bounds.isFiniteNonEmpty: return nil

        case .screen(let unit, let inset, _):
            let x = unit.physical(in: direction).x
            let top = min(bounds.maxY, screen.flatMap { unit.y == 0 ? statusBand(of: $0).minY : nil } ?? bounds.maxY)
            let point = CGPoint(x: bounds.minX + x * bounds.width + inset.width * (1 - 2 * x), y: top - unit.y * bounds.height - inset.height * (1 - 2 * unit.y))
            let offset = CGSize(width: unit.x > UnitPoint.center.x ? -advance : advance, height: unit.y > UnitPoint.center.y ? step : -step)
            let alignment = CGPoint(x: x, y: 1 - unit.y)
            let fittingBounds = limit.map { insetBounds($0, from: point, alignedAt: alignment) }
            return fitting(in: limit, scale: scale, room: fittingBounds?.size, offset: offset) { size in
                let frame = alignedFrame(size: size, anchorPoint: point, alignment: alignment)
                return fittingBounds.map { frame.clamped(to: $0) } ?? frame
            }

        case .cursor(nil, _): return nil
        case .cursor(let pointer?, let offset):
            let point = CGPoint(x: pointer.x + offset.width + advance, y: pointer.y + offset.height - step)
            return fitting(in: limit, scale: scale) { alignedFrame(size: $0, anchorPoint: point, alignment: CGPoint(x: 0.5, y: 1)) }

        case .anchored(let rect, let edge, let alignment, let margin, let flips):
            let edge = edge.physical(in: direction)
            let alignment = alignment.physical(in: direction)
            let room = limit.map { bounds in
                let preferred = edge.space(beyond: rect, margin: margin, within: bounds)
                let room = flips ? max(preferred, edge.opposite.space(beyond: rect, margin: margin, within: bounds)) : preferred
                let size = edge.isHorizontal ? CGSize(width: room, height: bounds.height) : CGSize(width: bounds.width, height: room)
                return size.isPositiveFinite ? size.capped(to: bounds.size) : bounds.size
            }
            return fitting(in: limit, scale: scale, room: room, offset: CGSize(width: advance, height: -step)) { size in
                resolveAnchored(anchorRect: rect, size: size, edge: edge, alignment: alignment, margin: margin, flipIfOverflow: flips, visibleBounds: bounds, constrained: false)
            }
        }
    }

    static func resolveAnchored(
        anchorRect: CGRect, size: CGSize, edge: Edge, alignment: UnitPoint = .center, margin: CGFloat, flipIfOverflow: Bool, visibleBounds: CGRect, constrained: Bool = true
    ) -> CGRect {
        let length = edge.oriented(size.width, size.height).0
        let room = edge.space(beyond: anchorRect, margin: margin, within: visibleBounds)
        let flip = flipIfOverflow && length > room && edge.opposite.space(beyond: anchorRect, margin: margin, within: visibleBounds) > room
        let frame = (flip ? edge.opposite : edge).candidateFrame(anchorRect: anchorRect, size: size, alignment: alignment, margin: margin)
        return constrained ? frame.clamped(to: visibleBounds) : frame
    }

    static func detached(_ frame: CGRect, availableSize: CGSize?, offscreen: WindowState?) -> Fitting {
        let screen = offscreen == nil ? targetScreen(for: frame, in: NSScreen.screens, fallback: nil) : nil
        let visible = offscreen?.screenVisibleFrame ?? screen?.visibleFrame ?? frame
        let scale = offscreen?.backingScaleFactor ?? screen?.backingScaleFactor ?? 1
        let bounds = (offscreen?.screenFrame ?? screen?.frame)?.intersects(frame) == true ? visible.union(frame) : visible
        let limit = visible.size.capped(to: availableSize)
        return Fitting(availableSize: limit) { size in CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height).clamped(to: bounds).pixelAligned(scale: scale) }
    }

    private static func insetBounds(_ bounds: CGRect, from point: CGPoint, alignedAt alignment: CGPoint) -> CGRect {
        func span(_ low: CGFloat, _ high: CGFloat, from origin: CGFloat, alignedAt side: CGFloat) -> (origin: CGFloat, length: CGFloat) {
            let start = side == 0 ? max(low, origin) : low
            return (start, (side == 1 ? min(high, origin) : high) - start)
        }
        let x = span(bounds.minX, bounds.maxX, from: point.x, alignedAt: alignment.x)
        let y = span(bounds.minY, bounds.maxY, from: point.y, alignedAt: alignment.y)
        return min(x.length, y.length) > 0 ? CGRect(x: x.origin, y: y.origin, width: x.length, height: y.length) : bounds
    }

    private static func fitting(in bounds: CGRect?, scale: CGFloat, room: CGSize? = nil, offset: CGSize = .zero, candidate: @escaping (CGSize) -> CGRect) -> Fitting {
        Fitting(availableSize: room ?? bounds?.size) { size in
            let frame = candidate(size).offsetBy(dx: offset.width, dy: offset.height)
            return (bounds.map { frame.clamped(to: $0) } ?? frame).pixelAligned(scale: scale)
        }
    }

    private static func alignedFrame(size: CGSize, anchorPoint: CGPoint, alignment: CGPoint) -> CGRect {
        CGRect(x: anchorPoint.x - size.width * alignment.x, y: anchorPoint.y - size.height * alignment.y, width: size.width, height: size.height)
    }

    // --- [SCREENS]

    static func matchedScreen(displayID: CGDirectDisplayID?, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let requested = displayID.flatMap { target in screens.first { $0.cgDirectDisplayID == target } }
        return requested ?? fallback.flatMap { previous in
            let id = previous.cgDirectDisplayID
            return screens.first { $0 === previous || (id != nil && $0.cgDirectDisplayID == id) }
        } ?? NSScreen.main ?? screens.first
    }

    private static func screen(for placement: PanelPlacement, referenceScreen: NSScreen?) -> NSScreen? {
        let screens = NSScreen.screens
        return switch placement {
        case .frame(let rect), .anchored(let rect, _, _, _, _): targetScreen(for: rect, in: screens, fallback: referenceScreen)
        case .cursor(let point, _): point.flatMap { pointer in screens.first { $0.frame.contains(pointer) } } ?? matchedScreen(displayID: nil, in: screens, fallback: referenceScreen)
        case .screen(_, _, let id): matchedScreen(displayID: id, in: screens, fallback: referenceScreen)
        case .notch, .beside: nil
        }
    }

    private static func targetScreen(for rect: CGRect, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let best = screens.lazy.compactMap { screen -> (screen: NSScreen, area: CGFloat, containsCenter: Bool)? in
            let overlap = rect.intersection(screen.frame)
            let area: CGFloat = overlap.isEmpty ? 0 : overlap.width * overlap.height
            let containsCenter = screen.frame.contains(center)
            return area > 0 || containsCenter ? (screen, area, containsCenter) : nil
        }.max { lhs, rhs in lhs.area == rhs.area ? !lhs.containsCenter && rhs.containsCenter : lhs.area < rhs.area }
        return best?.screen ?? matchedScreen(displayID: nil, in: screens, fallback: fallback)
    }
}

extension NSScreen { @MainActor var menuBarHeight: CGFloat { max(safeAreaInsets.top, frame.maxY - visibleFrame.maxY, NSStatusBar.system.thickness) } }

extension Edge {
    private func reach(of frame: CGRect) -> CGFloat { outward(CGVector(dx: frame.midX, dy: -frame.midY)) + oriented(frame.width, frame.height).0 / 2 }

    fileprivate func candidateFrame(anchorRect: CGRect, size: CGSize, alignment: UnitPoint, margin: CGFloat) -> CGRect {
        let over = CGRect(
            x: anchorRect.minX + (anchorRect.width - size.width) * alignment.x, y: anchorRect.minY + (anchorRect.height - size.height) * (1 - alignment.y), width: size.width, height: size.height)
        let travel = reach(of: anchorRect) + margin + oriented(size.width, size.height).0 - reach(of: over)
        return over.offsetBy(dx: outwardNormal.dx * travel, dy: -outwardNormal.dy * travel)
    }

    fileprivate func space(beyond anchor: CGRect, margin: CGFloat, within bounds: CGRect) -> CGFloat { reach(of: bounds) - reach(of: anchor) - margin }
}

extension UnitPoint { func physical(in direction: LayoutDirection) -> Self { direction == .rightToLeft ? Self(x: 1 - x, y: y) : self } }

struct FittedSize: Equatable, Sendable {
    private(set) var value: CGSize?
    private var direction = SIMD2<Double>.zero
    private var turns: [Duration] = []

    mutating func rest() { (direction, turns) = (.zero, []) }

    mutating func follow(_ measured: CGSize?, within room: CGSize?, at time: Duration, sizing: PanelSizing = .fitted, currentHeight: CGFloat? = nil) {
        self = measured.map { following($0, within: room, at: time, sizing: sizing, currentHeight: currentHeight) } ?? self
    }

    private func following(_ measured: CGSize, within room: CGSize?, at time: Duration, sizing: PanelSizing, currentHeight: CGFloat?) -> Self {
        let held = sizing.keepsTallestHeight ? currentHeight ?? value?.height ?? 0 : 0
        let asked = CGSize(width: measured.width, height: max(held, measured.height)).capped(to: room)
        let last = value?.capped(to: room) ?? asked
        let step = SIMD2(asked.width - last.width, asked.height - last.height)
        let limit = max(0, sizing.allowedReversals)
        let recent = turns.filter { time - $0 < sizing.reversalInterval }
        let turned = sizing.reversalInterval > .zero && any(step * direction .< 0) ? Array(recent.suffix(limit)) + [time] : recent
        let settled = turned.count > limit ? CGSize(width: max(asked.width, last.width), height: max(asked.height, last.height)) : asked
        return Self(value: settled, direction: direction.replacing(with: step, where: step .!= 0), turns: turned)
    }
}
