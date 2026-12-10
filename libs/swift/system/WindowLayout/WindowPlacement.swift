public import CoreGraphics
import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutAxis: String, Hashable, Codable, Sendable {
    case horizontal
    case vertical
}

public enum CenterMode: String, Hashable, Codable, Sendable {
    case geometric
    case macOS
}

public enum ResizeEdge: String, Hashable, Codable, Sendable, CaseIterable {
    case leading
    case trailing
    case top
    case bottom
}

public enum CustomAnchor: String, Hashable, Codable, Sendable, CaseIterable {
    case topLeading
    case top
    case topTrailing
    case leading
    case center
    case trailing
    case bottomLeading
    case bottom
    case bottomTrailing
    case macOSCenter
}

// --- [MODELS] --------------------------------------------------------------------------

public struct PlacementPadding: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let outer: PaddingInsets
    public let windowGap: Double
    public let skipInnerGapForCentering: Bool

    // --- [CONSTANTS]

    public static let zero = Self(outer: .zero, windowGap: 0, skipInnerGapForCentering: true)

    // --- [INITIALIZATION]

    public init(outer: PaddingInsets = .zero, windowGap: Double = 0, skipInnerGapForCentering: Bool = true) {
        self.outer = outer
        self.windowGap = windowGap
        self.skipInnerGapForCentering = skipInnerGapForCentering
    }
}

@TaggedEncodable
@TaggedDecodable
public enum CustomSizeMode: Hashable, Sendable {
    case fixed(size: CGSize)
    case preserve
    case initial
}

@TaggedEncodable
@TaggedDecodable
public enum CustomPositionMode: Hashable, Sendable {
    case anchor(anchor: CustomAnchor)
    case coordinates(point: CGPoint)
}

public enum MeasurementUnit: String, Hashable, Codable, Sendable {
    case points
    case percentage
}

public struct CustomPlacement: Hashable, Codable, Sendable {
    public let unit: MeasurementUnit
    public let sizeMode: CustomSizeMode
    public let positionMode: CustomPositionMode

    public init(unit: MeasurementUnit, sizeMode: CustomSizeMode, positionMode: CustomPositionMode) {
        self.unit = unit
        self.sizeMode = sizeMode
        self.positionMode = positionMode
    }
}

@TaggedEncodable
@TaggedDecodable
public enum WindowAction: Hashable, Sendable {
    case region(rect: CGRect)
    case snapRegion(rect: CGRect)
    case sized(width: Double, height: Double, anchor: CustomAnchor)
    case aligned(size: CGSize, at: CGPoint, alignment: CGPoint)
    case custom(placement: CustomPlacement)
    case center(mode: CenterMode)
    case reasonableSize
    case maximizeAxis(axis: LayoutAxis)
    case move(delta: CGVector)
    case resize(edge: ResizeEdge, delta: Double, pinThreshold: Double)
    case adjustSize(axis: LayoutAxis, delta: Double, pinThreshold: Double)
    case scaleUniform(factor: Double, minWidth: Double, minHeight: Double)
    case doubleAxis(axis: LayoutAxis)
    case halveAxis(axis: LayoutAxis)
    case proportional(from: CGRect, to: CGRect)
    case fill(avoiding: [CGRect])
}

public struct WindowPlacement: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let action: WindowAction
    public let frame: CGRect
    public let normalizedFrame: CGRect
    public let bounds: CGRect
    public let preservesOriginOnAccept: Bool

    // --- [CONSTANTS]

    public static let leftHalf = CGRect(x: 0, y: 0, width: 0.5, height: 1)
    public static let rightHalf = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
    public static let topHalf = CGRect(x: 0, y: 0, width: 1, height: 0.5)
    public static let bottomHalf = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
    public static let maximize = CGRect(x: 0, y: 0, width: 1, height: 1)
    public static let almostMaximize = CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    public static let leftThird = CGRect(x: 0, y: 0, width: 1.0 / 3, height: 1)
    public static let centerThird = CGRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 1)
    public static let rightThird = CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
    public static let leftTwoThirds = CGRect(x: 0, y: 0, width: 2.0 / 3, height: 1)
    public static let rightTwoThirds = CGRect(x: 1.0 / 3, y: 0, width: 2.0 / 3, height: 1)
    public static let todoSidebar = CGRect(x: 0.78, y: 0, width: 0.22, height: 1)

    // --- [OPERATIONS]

    public static func gridRegion(
        columns: Int,
        rows: Int,
        column: Int,
        row: Int,
        columnSpan: Int = 1,
        rowSpan: Int = 1,
    ) -> CGRect {
        let totalCols = max(1, columns)
        let totalRows = max(1, rows)
        let col = min(max(0, column), totalCols - 1)
        let r = min(max(0, row), totalRows - 1)
        let cSpan = min(max(1, columnSpan), totalCols - col)
        let rSpan = min(max(1, rowSpan), totalRows - r)
        return CGRect(
            x: Double(col) / Double(totalCols),
            y: Double(r) / Double(totalRows),
            width: Double(cSpan) / Double(totalCols),
            height: Double(rSpan) / Double(totalRows),
        )
    }

    public func frame(accepting size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let clampedWidth = min(size.width, bounds.width)
        let clampedHeight = min(size.height, bounds.height)
        let proposedX: Double =
            preservesOriginOnAccept && size.width > frame.width
            ? min(frame.minX, bounds.maxX - clampedWidth)
            : frame.minX
        let proposedY: Double =
            preservesOriginOnAccept && size.height > frame.height
            ? min(frame.minY, bounds.maxY - clampedHeight)
            : frame.minY
        let originX = min(max(proposedX, bounds.minX), bounds.maxX - clampedWidth)
        let originY = min(max(proposedY, bounds.minY), bounds.maxY - clampedHeight)
        return CGRect(x: originX, y: originY, width: clampedWidth, height: clampedHeight)
    }

    public static func resolve(
        _ action: WindowAction,
        in bounds: CGRect,
        currentFrame: CGRect? = nil,
        initialFrame: CGRect? = nil,
        lastAppliedFrame: CGRect? = nil,
        padding: PlacementPadding = .zero,
        minimumSize: CGSize = CGSize(width: 100, height: 100),
    ) -> Self? {
        let usable = applyOuterInsets(to: bounds, outer: padding.outer)
        guard usable.width > 0, usable.height > 0 else { return nil }
        let anchor = lastAppliedFrame ?? currentFrame
        let rawResolved: (frame: CGRect, preserveOrigin: Bool)? =
            switch action {
                case .region(let unit):
                    (applyInnerGaps(DisplayFrame.denormalizedRect(unit, within: usable), unit: unit, gap: padding.windowGap), false)
                case .snapRegion(let unit):
                    (applyInnerGaps(DisplayFrame.denormalizedRect(unit, within: usable), unit: unit, gap: padding.windowGap), true)
                case .sized(let width, let height, let customAnchor):
                    (anchoredRect(size: CGSize(width: min(width, usable.width), height: min(height, usable.height)), anchor: customAnchor, in: usable), false)
                case .aligned(let size, let point, let align):
                    (alignedRect(size: size, at: point, alignment: align, in: usable), false)
                case .custom(let placement):
                    resolveCustom(placement, in: usable, currentFrame: currentFrame, initialFrame: initialFrame).map { rect in (rect, false) }
                case .center(let mode):
                    currentFrame.map { current in (centerRect(size: current.size, mode: mode, in: usable), false) }
                case .reasonableSize:
                    (reasonableRect(in: usable), false)
                case .maximizeAxis(let axis):
                    currentFrame.map { current in (maximizeAxisRect(axis, current: current, in: usable), false) }
                case .move(let delta):
                    anchor.map { current in (DisplayFrame.clampedRect(current.offsetBy(dx: delta.dx, dy: delta.dy), to: usable), false) }
                case .resize(let edge, let delta, let pinThreshold):
                    anchor.map { current in (resizeEdge(edge, delta: delta, on: current, in: usable, pinThreshold: pinThreshold, minSize: minimumSize), false) }
                case .adjustSize(let axis, let delta, let pinThreshold):
                    anchor.map { current in (adjustAxis(axis, delta: delta, on: current, in: usable, pinThreshold: pinThreshold, minSize: minimumSize), false) }
                case .scaleUniform(let factor, let minWidth, let minHeight):
                    anchor.map { current in (scaleRect(current, factor: factor, minSize: CGSize(width: minWidth, height: minHeight), in: usable), false) }
                case .doubleAxis(let axis):
                    anchor.map { current in (multiplyAxis(axis, factor: 2, on: current, in: usable, minSize: minimumSize), false) }
                case .halveAxis(let axis):
                    anchor.map { current in (multiplyAxis(axis, factor: 0.5, on: current, in: usable, minSize: minimumSize), false) }
                case .proportional(let source, let target):
                    currentFrame.map { current in
                        let normalized = DisplayFrame.normalizedRect(current, within: source)
                        return (DisplayFrame.clampedRect(DisplayFrame.denormalizedRect(normalized, within: target), to: applyOuterInsets(to: target, outer: padding.outer)), false)
                    }
                case .fill(let obstacles):
                    largestEmptyRect(in: usable, avoiding: obstacles, gap: padding.windowGap, minSize: minimumSize).map { rect in (rect, false) }
            }
        guard let rawResolved else { return nil }
        let normalized = DisplayFrame.normalizedRect(rawResolved.frame, within: bounds)
        return Self(
            action: action,
            frame: rawResolved.frame,
            normalizedFrame: normalized,
            bounds: bounds,
            preservesOriginOnAccept: rawResolved.preserveOrigin,
        )
    }

    // --- [RECT_CALCULATION]

    private static func applyOuterInsets(to rect: CGRect, outer: PaddingInsets) -> CGRect {
        CGRect(
            x: rect.minX + outer.left,
            y: rect.minY + outer.top,
            width: max(0, rect.width - outer.left - outer.right),
            height: max(0, rect.height - outer.top - outer.bottom),
        )
    }

    private static func applyInnerGaps(_ rect: CGRect, unit: CGRect, gap: Double) -> CGRect {
        guard gap > 0 else { return rect }
        let halfGap = gap / 2
        let leftInset = unit.minX > 0.001 ? halfGap : 0
        let rightInset = unit.maxX < 0.999 ? halfGap : 0
        let topInset = unit.minY > 0.001 ? halfGap : 0
        let bottomInset = unit.maxY < 0.999 ? halfGap : 0
        return CGRect(
            x: rect.minX + leftInset,
            y: rect.minY + topInset,
            width: max(1, rect.width - leftInset - rightInset),
            height: max(1, rect.height - topInset - bottomInset),
        )
    }

    private static func centerRect(size: CGSize, mode: CenterMode, in bounds: CGRect) -> CGRect {
        let clampedW = min(size.width, bounds.width)
        let clampedH = min(size.height, bounds.height)
        let x = bounds.minX + (bounds.width - clampedW) / 2
        let y: Double =
            switch mode {
                case .geometric:
                    bounds.minY + (bounds.height - clampedH) / 2
                case .macOS:
                    bounds.minY + max(0, min(bounds.height - clampedH, bounds.height / 2 - clampedH / 2 + (0.5 * (clampedH / bounds.height) - 0.5) * (bounds.height / 2)))
            }
        return CGRect(x: x, y: y, width: clampedW, height: clampedH)
    }

    private static func reasonableRect(in bounds: CGRect) -> CGRect {
        let width = min(bounds.width * 0.6, 1025)
        let height = min(bounds.height * 0.6, 900)
        return centerRect(size: CGSize(width: width, height: height), mode: .geometric, in: bounds)
    }

    private static func maximizeAxisRect(_ axis: LayoutAxis, current: CGRect, in bounds: CGRect) -> CGRect {
        switch axis {
            case .horizontal:
                CGRect(x: bounds.minX, y: current.minY, width: max(1, bounds.width), height: current.height)
            case .vertical:
                CGRect(x: current.minX, y: bounds.minY, width: current.width, height: max(1, bounds.height))
        }
    }

    private static func anchoredRect(size: CGSize, anchor: CustomAnchor, in bounds: CGRect) -> CGRect {
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let x: Double =
            switch anchor {
                case .topLeading, .leading, .bottomLeading: bounds.minX
                case .top, .center, .bottom, .macOSCenter: bounds.minX + (bounds.width - width) / 2
                case .topTrailing, .trailing, .bottomTrailing: bounds.maxX - width
            }
        let y: Double =
            switch anchor {
                case .topLeading, .top, .topTrailing: bounds.minY
                case .leading, .center, .trailing: bounds.minY + (bounds.height - height) / 2
                case .bottomLeading, .bottom, .bottomTrailing: bounds.maxY - height
                case .macOSCenter: centerRect(size: CGSize(width: width, height: height), mode: .macOS, in: bounds).minY
            }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func alignedRect(size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect) -> CGRect {
        let clampedSize = CGSize(width: min(max(1, size.width), bounds.width), height: min(max(1, size.height), bounds.height))
        let origin = CGPoint(x: point.x - clampedSize.width * alignment.x, y: point.y - clampedSize.height * alignment.y)
        return DisplayFrame.clampedRect(CGRect(origin: origin, size: clampedSize), to: bounds)
    }

    private static func resolveCustom(_ custom: CustomPlacement, in bounds: CGRect, currentFrame: CGRect?, initialFrame: CGRect?) -> CGRect? {
        let size: CGSize? =
            switch custom.sizeMode {
                case .fixed(let raw):
                    switch custom.unit {
                        case .points: raw
                        case .percentage: CGSize(width: bounds.width * (raw.width / 100), height: bounds.height * (raw.height / 100))
                    }
                case .preserve: currentFrame?.size
                case .initial: initialFrame?.size
            }
        guard let size else { return nil }
        let clampedSize = CGSize(width: min(max(1, size.width), bounds.width), height: min(max(1, size.height), bounds.height))
        switch custom.positionMode {
            case .anchor(let anchor):
                return anchoredRect(size: clampedSize, anchor: anchor, in: bounds)
            case .coordinates(let point):
                let origin: CGPoint =
                    switch custom.unit {
                        case .points: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
                        case .percentage: CGPoint(x: bounds.minX + bounds.width * (point.x / 100), y: bounds.minY + bounds.height * (point.y / 100))
                    }
                return DisplayFrame.clampedRect(CGRect(origin: origin, size: clampedSize), to: bounds)
        }
    }

    private static func resizeEdge(_ edge: ResizeEdge, delta: Double, on rect: CGRect, in bounds: CGRect, pinThreshold: Double, minSize: CGSize) -> CGRect {
        let newMinX = edge == .leading ? min(rect.maxX - minSize.width, max(bounds.minX, rect.minX - delta)) : rect.minX
        let newMaxX = edge == .trailing ? max(rect.minX + minSize.width, min(bounds.maxX, rect.maxX + delta)) : rect.maxX
        let newMinY = edge == .top ? min(rect.maxY - minSize.height, max(bounds.minY, rect.minY - delta)) : rect.minY
        let newMaxY = edge == .bottom ? max(rect.minY + minSize.height, min(bounds.maxY, rect.maxY + delta)) : rect.maxY
        let pinnedMinX = edge != .leading && abs(rect.minX - bounds.minX) <= pinThreshold ? bounds.minX : newMinX
        let pinnedMinY = edge != .top && abs(rect.minY - bounds.minY) <= pinThreshold ? bounds.minY : newMinY
        let pinnedMaxX = edge != .trailing && abs(rect.maxX - bounds.maxX) <= pinThreshold ? bounds.maxX : newMaxX
        let pinnedMaxY = edge != .bottom && abs(rect.maxY - bounds.maxY) <= pinThreshold ? bounds.maxY : newMaxY
        return DisplayFrame.clampedRect(
            CGRect(x: pinnedMinX, y: pinnedMinY, width: max(minSize.width, pinnedMaxX - pinnedMinX), height: max(minSize.height, pinnedMaxY - pinnedMinY)),
            to: bounds,
        )
    }

    private static func adjustAxis(_ axis: LayoutAxis, delta: Double, on rect: CGRect, in bounds: CGRect, pinThreshold: Double, minSize: CGSize) -> CGRect {
        switch axis {
            case .horizontal:
                let touchingLeft = abs(rect.minX - bounds.minX) <= pinThreshold
                let touchingRight = abs(rect.maxX - bounds.maxX) <= pinThreshold
                if touchingLeft, !touchingRight {
                    return resizeEdge(.trailing, delta: delta, on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                }
                if touchingRight, !touchingLeft {
                    return resizeEdge(.leading, delta: delta, on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                }
                let targetW = min(bounds.width, max(minSize.width, rect.width + delta))
                return DisplayFrame.clampedRect(CGRect(x: rect.midX - targetW / 2, y: rect.minY, width: targetW, height: rect.height), to: bounds)
            case .vertical:
                let touchingTop = abs(rect.minY - bounds.minY) <= pinThreshold
                let touchingBottom = abs(rect.maxY - bounds.maxY) <= pinThreshold
                if touchingTop, !touchingBottom {
                    return resizeEdge(.bottom, delta: delta, on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                }
                if touchingBottom, !touchingTop {
                    return resizeEdge(.top, delta: delta, on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                }
                let targetH = min(bounds.height, max(minSize.height, rect.height + delta))
                return DisplayFrame.clampedRect(CGRect(x: rect.minX, y: rect.midY - targetH / 2, width: rect.width, height: targetH), to: bounds)
        }
    }

    private static func scaleRect(_ rect: CGRect, factor: Double, minSize: CGSize, in bounds: CGRect) -> CGRect {
        let width = min(bounds.width, max(minSize.width, rect.width * factor))
        let height = min(bounds.height, max(minSize.height, rect.height * factor))
        return DisplayFrame.clampedRect(CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height), to: bounds)
    }

    private static func multiplyAxis(_ axis: LayoutAxis, factor: Double, on rect: CGRect, in bounds: CGRect, minSize: CGSize) -> CGRect {
        switch axis {
            case .horizontal:
                let width = min(bounds.width, max(minSize.width, rect.width * factor))
                return DisplayFrame.clampedRect(CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height), to: bounds)
            case .vertical:
                let height = min(bounds.height, max(minSize.height, rect.height * factor))
                return DisplayFrame.clampedRect(CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height), to: bounds)
        }
    }

    private static func largestEmptyRect(in bounds: CGRect, avoiding obstacles: [CGRect], gap: Double, minSize: CGSize) -> CGRect? {
        let clipped = obstacles.compactMap { obstacle -> CGRect? in
            let padded = obstacle.insetBy(dx: -gap, dy: -gap).intersection(bounds)
            return padded.isNull || padded.isEmpty ? nil : padded
        }
        guard !clipped.isEmpty else { return bounds }
        let xs = Array(Set([bounds.minX, bounds.maxX] + clipped.flatMap { rect in [rect.minX, rect.maxX] })).sorted()
        let ys = Array(Set([bounds.minY, bounds.maxY] + clipped.flatMap { rect in [rect.minY, rect.maxY] })).sorted()
        let xSpans: [(min: Double, width: Double)] = xs.indices.flatMap { i in
            ((i + 1)..<xs.count).compactMap { j in
                let width = xs[j] - xs[i]
                return width >= minSize.width ? (xs[i], width) : nil
            }
        }
        let ySpans: [(min: Double, height: Double)] = ys.indices.flatMap { k in
            ((k + 1)..<ys.count).compactMap { l in
                let height = ys[l] - ys[k]
                return height >= minSize.height ? (ys[k], height) : nil
            }
        }
        let candidates: [CGRect] = xSpans.flatMap { xSpan in
            ySpans.compactMap { ySpan in
                let rect = CGRect(x: xSpan.min, y: ySpan.min, width: xSpan.width, height: ySpan.height)
                let overlaps = clipped.contains { obstacle in
                    let overlap = rect.intersection(obstacle)
                    return !overlap.isNull && overlap.width > 0.5 && overlap.height > 0.5
                }
                return overlaps ? nil : rect
            }
        }
        return candidates.max { lhs, rhs in (lhs.width * lhs.height) < (rhs.width * rhs.height) }
    }
}
