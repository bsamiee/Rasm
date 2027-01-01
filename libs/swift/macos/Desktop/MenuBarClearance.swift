internal import AppKit
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct MenuBarClearance: Hashable, Sendable {
    public let displayID: Display.ID
    public let displayBounds: CGRect
    public let menuBarHeight: Double
    public let leftOccupiedMaxX: Double
    public let rightOccupiedMinX: Double
    public let notch: Range<Double>?

    public init(displayID: Display.ID, displayBounds: CGRect, menuBarHeight: Double, leftOccupiedMaxX: Double, rightOccupiedMinX: Double, notch: Range<Double>? = nil) {
        (self.displayID, self.displayBounds) = (displayID, displayBounds)
        let valid =
            displayBounds.isFiniteNonEmpty && menuBarHeight.isFinite && menuBarHeight > 0 && menuBarHeight <= displayBounds.height && leftOccupiedMaxX.isFinite && rightOccupiedMinX.isFinite
            && (notch.map { $0.lowerBound.isFinite && $0.upperBound.isFinite } ?? true)
        let left = valid ? min(displayBounds.maxX, max(displayBounds.minX, leftOccupiedMaxX)) : 0
        self.menuBarHeight = valid ? menuBarHeight : 0
        self.leftOccupiedMaxX = left
        self.rightOccupiedMinX = valid ? min(displayBounds.maxX, max(left, rightOccupiedMinX)) : left
        self.notch = valid ? notch?.clamped(to: displayBounds.minX..<displayBounds.maxX) : nil
    }

    private var available: RangeSet<Double> {
        let free = RangeSet(leftOccupiedMaxX..<rightOccupiedMinX)
        return notch.map { free.subtracting(RangeSet($0)) } ?? free
    }

    public var clearSpans: [Range<Double>] { Array(available.ranges) }
    public var clearSpan: Range<Double>? { available.ranges.max { first, second in first.upperBound - first.lowerBound < second.upperBound - second.lowerBound } }
    public var unobstructedWidth: Double { clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0 }

    public func translated(to frame: CGRect, on id: Display.ID) -> Self? {
        let shift = Double(frame.minX - displayBounds.minX)
        return menuBarHeight > 0 && shift.isFinite && id == displayID && frame.isFiniteNonEmpty && frame.size == displayBounds.size
            ? Self(
                displayID: id, displayBounds: frame, menuBarHeight: menuBarHeight, leftOccupiedMaxX: leftOccupiedMaxX + shift, rightOccupiedMinX: rightOccupiedMinX + shift,
                notch: notch.map { notch in notch.lowerBound + shift..<notch.upperBound + shift }) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public var menuBarBounds: CGRect {
        let bounds = configuration.bounds
        return bounds.divided(atDistance: max(0, visibleBounds.minY - bounds.minY), from: .minYEdge).slice
    }

    @MainActor public var nominalMenuBarHeight: CGFloat { max(safeAreaInsets.top, menuBarBounds.height, NSStatusBar.system.thickness) }

    public func menuBarClearance(menus: [CGRect] = [], statusItems: [CGRect] = [], maximumStatusItemWidthFraction: Double? = nil, minimumHeight: Double = 0) -> MenuBarClearance {
        let bounds = configuration.bounds
        let visible = menuBarBounds
        let bar = minimumHeight > visible.height ? bounds.divided(atDistance: minimumHeight, from: .minYEdge).slice : visible
        let limit = maximumStatusItemWidthFraction.map { $0 * bar.width } ?? .infinity
        let left = menus.lazy.filter(bar.intersects).map(\.maxX).max() ?? bar.minX
        let right = statusItems.lazy.filter { $0.width < limit && bar.intersects($0) }.map(\.minX).min() ?? bar.maxX
        return MenuBarClearance(
            displayID: id, displayBounds: bounds, menuBarHeight: bar.height, leftOccupiedMaxX: left, rightOccupiedMinX: right,
            notch: notch.flatMap { area in area.isFiniteNonEmpty && bar.intersects(area) ? area.minX..<area.maxX : nil })
    }
}
