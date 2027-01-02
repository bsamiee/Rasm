public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PaddingInsets: Hashable, Sendable {
    public static let zero = Self()

    public var top: Double = 0
    public var bottom: Double = 0
    public var left: Double = 0
    public var right: Double = 0

    public init(_ gap: CGSize) { self.init(top: gap.height, bottom: gap.height, left: gap.width, right: gap.width) }

    public static func uniform(_ inset: Double) -> Self { Self(CGSize(width: inset, height: inset)) }

    public subscript(edge: Direction) -> Double {
        get { self[keyPath: edge.inset] }
        set { self[keyPath: edge.inset] = newValue }
    }

    public func insetting(_ rect: CGRect, minimumSize: CGSize = .zero) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top, width: max(minimumSize.width, rect.width - left - right), height: max(minimumSize.height, rect.height - top - bottom))
    }
}

extension Direction {
    fileprivate var inset: WritableKeyPath<PaddingInsets, Double> {
        switch self {
        case .left: \.left
        case .right: \.right
        case .up: \.top
        case .down: \.bottom
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct PaddingPolicy: Hashable, Sendable {
    public var outer: PaddingInsets = .zero
    public var externalBars: PaddingInsets = .zero
    public var windowGap: CGSize = .zero
    public var ignoreNotch: Bool = false
    public var minimumDiagonalInches: Double = 0
    public var stageManagerStrip: Double = 0
    public var stageManagerGap: Double = 0
    public var skipInnerGapForCentering: Bool = true
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Display {
    public func paddedBounds(using policy: PaddingPolicy = PaddingPolicy()) -> CGRect {
        let bounds = configuration.bounds
        let top = policy.ignoreNotch ? visibleBounds.minY : usableBounds.minY
        let base = top < usableBounds.minY ? CGRect(x: usableBounds.minX, y: top, width: usableBounds.width, height: usableBounds.maxY - top) : usableBounds
        let padding = Direction.allCases.reduce(into: policy.outer) { insets, edge in
            let margin = bounds.facing(edge).maxX - base.facing(edge).maxX
            let strip = stageManagerExtent.map { max(0, $0 + policy.stageManagerGap - margin) } ?? policy.stageManagerStrip
            insets[edge] += policy.externalBars[edge] + (edge == stageManagerEdge ? strip : 0)
        }
        return configuration.diagonalInches >= policy.minimumDiagonalInches ? padding.insetting(base) : base
    }

    public func measuring(stageManagerWindows windows: some Sequence<CGRect>, minimumThumbnail: Double = 16, maximumFraction: Double = 0.25, last: Double? = nil) -> Self {
        let bounds = configuration.bounds
        var measured = self
        measured.stageManagerExtent = stageManagerEdge.flatMap { edge in
            let limit = bounds.facing(edge)
            let maximum = limit.width * min(max(0, maximumFraction), 1)
            let extents = windows.lazy.filter { window in window.isFiniteNonEmpty && bounds.contains(window) && min(window.width, window.height) >= minimumThumbnail }.compactMap { window -> Double? in
                let strip = window.facing(edge)
                let extent = limit.maxX - strip.minX
                return limit.maxX - strip.maxX < strip.width && extent <= maximum ? extent : nil
            }
            return extents.max() ?? last
        }
        return measured
    }
}
