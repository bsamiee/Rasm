public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum CooperativeResizeSolver: Sendable {
    // --- [RESIZE]

    public static func resize<WindowID: Hashable & Sendable>(
        anchorID: WindowID,
        to proposedFrame: CGRect,
        among frames: [WindowID: CGRect],
        in bounds: CGRect,
        tolerance: Double = 6,
        minSize: CGSize = CGSize(width: 100, height: 100),
    ) -> [WindowID: CGRect] {
        guard let original = frames[anchorID] else { return frames }
        let anchorX = Span.along(original, axis: .horizontal)
        let anchorY = Span.along(original, axis: .vertical)
        let neighbors = frames.filter { pair in pair.key != anchorID }.mapValues { frame in
            let x = Span.along(frame, axis: .horizontal)
            let y = Span.along(frame, axis: .vertical)
            let xContact = x.contact(with: anchorX, tolerance: tolerance)
            let yContact = y.contact(with: anchorY, tolerance: tolerance)
            return (
                x: yContact != nil || y.overlap(with: anchorY) > tolerance ? xContact : nil,
                y: xContact != nil || x.overlap(with: anchorX) > tolerance ? yContact : nil,
            )
        }
        let clamped = DisplayFrame.clampedRect(proposedFrame, to: bounds, minSize: minSize)
        let x = anchorX.resized(
            to: .along(proposedFrame, axis: .horizontal),
            fallback: .along(clamped, axis: .horizontal),
            among: neighbors.values.compactMap(\.x),
            in: .along(bounds, axis: .horizontal),
            minimum: minSize.width,
        )
        let y = anchorY.resized(
            to: .along(proposedFrame, axis: .vertical),
            fallback: .along(clamped, axis: .vertical),
            among: neighbors.values.compactMap(\.y),
            in: .along(bounds, axis: .vertical),
            minimum: minSize.height,
        )
        return Dictionary(
            uniqueKeysWithValues: frames.map { id, frame in
                guard id != anchorID else { return (id, CGRect(x: x.lower, y: y.lower, width: x.length, height: y.length)) }
                let horizontal = neighbors[id]?.x?.following(x) ?? .along(frame, axis: .horizontal)
                let vertical = neighbors[id]?.y?.following(y) ?? .along(frame, axis: .vertical)
                return (id, CGRect(x: horizontal.lower, y: vertical.lower, width: horizontal.length, height: vertical.length))
            }
        )
    }

    // --- [CONTACTS]

    private enum Edge: Sendable { case start, end }

    private struct Contact: Sendable {
        let span: Span
        let edge: Edge
        let gap: CGFloat

        func limits(in bounds: Span, minimum: CGFloat) -> Span {
            let length = min(minimum, span.length)
            return switch edge {
                case .start: Span(lower: span.lower + length + gap, upper: bounds.upper + gap)
                case .end: Span(lower: bounds.lower - gap, upper: span.upper - length - gap)
            }
        }

        func following(_ anchor: Span) -> Span {
            switch edge {
                case .start: Span(lower: span.lower, upper: anchor.lower - gap)
                case .end: Span(lower: anchor.upper + gap, upper: span.upper)
            }
        }
    }

    private struct Span: Sendable {
        // --- [PROPERTIES]

        let lower: CGFloat
        let upper: CGFloat
        var length: CGFloat { upper - lower }

        // --- [GEOMETRY]

        static func along(_ frame: CGRect, axis: LayoutAxis) -> Self {
            switch axis {
                case .horizontal: Self(lower: frame.minX, upper: frame.maxX)
                case .vertical: Self(lower: frame.minY, upper: frame.maxY)
            }
        }

        func overlap(with other: Self) -> CGFloat { min(upper, other.upper) - max(lower, other.lower) }
        func intersection(with other: Self) -> Self { Self(lower: max(lower, other.lower), upper: min(upper, other.upper)) }
        func clamping(_ value: CGFloat) -> CGFloat { min(max(lower, value), upper) }

        func contact(with anchor: Self, tolerance: CGFloat) -> Contact? {
            let startGap = anchor.lower - upper
            let endGap = lower - anchor.upper
            return switch (abs(startGap) <= tolerance, abs(endGap) <= tolerance) {
                case (true, false): Contact(span: self, edge: .start, gap: startGap)
                case (false, true): Contact(span: self, edge: .end, gap: endGap)
                case (true, true):
                    abs(startGap) <= abs(endGap)
                        ? Contact(span: self, edge: .start, gap: startGap) : Contact(span: self, edge: .end, gap: endGap)
                case (false, false): nil
            }
        }

        // --- [CONSTRAINT_SOLVING]

        func resized(to proposal: Self, fallback: Self, among contacts: [Contact], in bounds: Self, minimum: CGFloat) -> Self {
            guard !contacts.isEmpty else { return fallback }
            let limits = contacts.reduce((start: bounds, end: bounds)) { limits, contact in
                let permitted = contact.limits(in: bounds, minimum: max(0, minimum))
                return switch contact.edge {
                    case .start: (limits.start.intersection(with: permitted), limits.end)
                    case .end: (limits.start, limits.end.intersection(with: permitted))
                }
            }
            guard limits.start.length >= 0, limits.end.length >= 0, limits.start.lower <= limits.end.upper else { return self }
            let minLength = min(max(0, minimum), limits.end.upper - limits.start.lower)
            let starts = Self(lower: limits.start.lower, upper: min(limits.start.upper, limits.end.upper - minLength))
            let ends = Self(lower: max(limits.end.lower, limits.start.lower + minLength), upper: limits.end.upper)
            let start = starts.clamping(proposal.lower)
            let end = ends.clamping(proposal.upper)
            return abs(proposal.lower - lower) > abs(proposal.upper - upper)
                ? Self(lower: min(start, end - minLength), upper: end)
                : Self(lower: start, upper: max(end, start + minLength))
        }
    }
}
