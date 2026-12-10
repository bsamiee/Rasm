public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum CooperativeResizeSolver: Sendable {
    public static func resize<WindowID: Hashable & Sendable>(
        anchorID: WindowID,
        to proposedFrame: CGRect,
        among frames: [WindowID: CGRect],
        in bounds: CGRect,
        tolerance: Double = 6,
        minSize: CGSize = CGSize(width: 100, height: 100),
    ) -> [WindowID: CGRect] {
        guard let original = frames[anchorID] else { return frames }
        let clampedPrimary = DisplayFrame.clampedRect(proposedFrame, to: bounds, minSize: minSize)
        return Dictionary(
            uniqueKeysWithValues: frames.map { id, frame in
                guard id != anchorID else { return (id, clampedPrimary) }
                let (minX, width) =
                    verticalOverlap(frame, original) > tolerance
                    ? adjustedAxisSpan(
                        siblingRange: (frame.minX, frame.maxX),
                        originalRange: (original.minX, original.maxX),
                        primaryRange: (clampedPrimary.minX, clampedPrimary.maxX),
                        boundsRange: (bounds.minX, bounds.maxX),
                        minSpan: minSize.width,
                        tolerance: tolerance,
                    )
                    : (Double(frame.minX), Double(frame.width))
                let (minY, height) =
                    horizontalOverlap(frame, original) > tolerance
                    ? adjustedAxisSpan(
                        siblingRange: (frame.minY, frame.maxY),
                        originalRange: (original.minY, original.maxY),
                        primaryRange: (clampedPrimary.minY, clampedPrimary.maxY),
                        boundsRange: (bounds.minY, bounds.maxY),
                        minSpan: minSize.height,
                        tolerance: tolerance,
                    )
                    : (Double(frame.minY), Double(frame.height))
                return (id, CGRect(x: minX, y: minY, width: width, height: height))
            }
        )
    }

    // --- [AXIS_ADJUSTMENT]

    private static func adjustedAxisSpan(
        siblingRange: (min: Double, max: Double),
        originalRange: (min: Double, max: Double),
        primaryRange: (min: Double, max: Double),
        boundsRange: (min: Double, max: Double),
        minSpan: Double,
        tolerance: Double,
    ) -> (origin: Double, span: Double) {
        let dMin = primaryRange.min - originalRange.min
        let dMax = primaryRange.max - originalRange.max
        let sharesStart = abs(siblingRange.max - originalRange.min) <= tolerance && abs(dMin) > 0.01
        let sharesEnd = abs(siblingRange.min - originalRange.max) <= tolerance && abs(dMax) > 0.01
        if sharesStart {
            let newMax = min(primaryRange.min - (originalRange.min - siblingRange.max), boundsRange.max)
            return (siblingRange.min, max(minSpan, newMax - siblingRange.min))
        }
        if sharesEnd {
            let gap = siblingRange.min - originalRange.max
            let newMin = max(boundsRange.min, primaryRange.max + gap)
            return (newMin, max(minSpan, siblingRange.max - newMin))
        }
        return (siblingRange.min, siblingRange.max - siblingRange.min)
    }

    private static func horizontalOverlap(_ lhs: CGRect, _ rhs: CGRect) -> Double {
        max(0, min(lhs.maxX, rhs.maxX) - max(lhs.minX, rhs.minX))
    }

    private static func verticalOverlap(_ lhs: CGRect, _ rhs: CGRect) -> Double {
        max(0, min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY))
    }
}
