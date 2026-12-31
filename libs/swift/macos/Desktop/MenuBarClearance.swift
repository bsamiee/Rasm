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
        (self.displayID, self.displayBounds, self.notch) = (displayID, displayBounds, notch)
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftOccupiedMaxX = leftOccupiedMaxX
        self.rightOccupiedMinX = max(leftOccupiedMaxX, rightOccupiedMinX)
    }

    public var clearSpans: [Range<Double>] { Array(RangeSet(leftOccupiedMaxX..<rightOccupiedMinX).subtracting(notch.map(RangeSet.init) ?? RangeSet()).ranges) }

    public var clearSpan: Range<Double>? { clearSpans.max { first, second in first.upperBound - first.lowerBound < second.upperBound - second.lowerBound } }

    public var unobstructedWidth: Double { clearSpan.map { span in span.upperBound - span.lowerBound } ?? 0 }

    public func translated(to frame: CGRect, on id: Display.ID) -> Self? {
        let shift = Double(frame.minX - displayBounds.minX)
        return id == displayID && frame.isFiniteNonEmpty && displayBounds.isFiniteNonEmpty && frame.size == displayBounds.size
            ? Self(
                displayID: id, displayBounds: frame, menuBarHeight: menuBarHeight, leftOccupiedMaxX: leftOccupiedMaxX + shift, rightOccupiedMinX: rightOccupiedMinX + shift,
                notch: notch.map { notch in notch.lowerBound + shift..<notch.upperBound + shift }) : nil
    }
}
