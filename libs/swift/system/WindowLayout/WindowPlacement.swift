public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutAxis: String, Hashable, Codable, Sendable {
    // --- [CASES]

    case horizontal
    case vertical

    // --- [GEOMETRY]

    public var opposite: Self {
        switch self {
            case .horizontal: .vertical
            case .vertical: .horizontal
        }
    }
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

public enum MeasurementUnit: String, Hashable, Codable, Sendable {
    case points
    case percentage
}

// --- [MODELS] --------------------------------------------------------------------------

public struct PlacementPadding: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let outer: PaddingInsets
    public let windowGap: Double
    public let skipInnerGapForCentering: Bool

    // --- [CONSTANTS]

    public static let zero = Self()

    // --- [INITIALIZATION]

    public init(outer: PaddingInsets = .zero, windowGap: Double = 0, skipInnerGapForCentering: Bool = true) {
        self.outer = outer
        self.windowGap = windowGap
        self.skipInnerGapForCentering = skipInnerGapForCentering
    }
}

public struct ReasonableSizePolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let ratio: Double
    public let maximumSize: CGSize

    // --- [CONSTANTS]

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(ratio: Double = 0.6, maximumSize: CGSize = CGSize(width: 1025, height: 900)) {
        self.ratio = ratio
        self.maximumSize = maximumSize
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
    // --- [CASES]

    case region(rect: CGRect)
    case snapRegion(rect: CGRect)
    case sized(width: Double, height: Double, anchor: CustomAnchor)
    case aligned(size: CGSize, at: CGPoint, alignment: CGPoint)
    case custom(placement: CustomPlacement)
    case center(mode: CenterMode)
    case reasonableSize
    case maximizeAxis(axis: LayoutAxis)
    case move(delta: CGVector)
    case resize(edges: Set<LayoutEdge>, delta: CGVector, pinThreshold: Double)
    case adjustSize(axis: LayoutAxis, delta: Double, pinThreshold: Double)
    case scaleUniform(factor: Double, minWidth: Double, minHeight: Double)
    case doubleAxis(axis: LayoutAxis)
    case halveAxis(axis: LayoutAxis)
    case proportional(from: CGRect, to: CGRect)
    case fill(avoiding: [CGRect])

    // --- [RESIZE]

    public static func resize(edge: ResizeEdge, delta: Double, pinThreshold: Double) -> Self {
        let (selectedEdge, displacement): (LayoutEdge, CGVector) =
            switch edge {
                case .leading: (.minX, CGVector(dx: -delta, dy: 0))
                case .trailing: (.maxX, CGVector(dx: delta, dy: 0))
                case .top: (.minY, CGVector(dx: 0, dy: -delta))
                case .bottom: (.maxY, CGVector(dx: 0, dy: delta))
            }
        return .resize(edges: [selectedEdge], delta: displacement, pinThreshold: pinThreshold)
    }
}

public struct WindowPlacement: Hashable, Codable, Sendable {
    // --- [PRESETS]

    public enum PlacementPreset: String, CaseIterable, Hashable, Codable, Sendable {
        // --- [CASES]

        case leftHalf = "left-half"
        case rightHalf = "right-half"
        case topHalf = "top-half"
        case bottomHalf = "bottom-half"
        case centerHalf = "center-half"
        case verticalCenterHalf = "vertical-center-half"
        case topLeft = "top-left"
        case topRight = "top-right"
        case bottomLeft = "bottom-left"
        case bottomRight = "bottom-right"
        case leftThird = "left-third"
        case centerThird = "center-third"
        case rightThird = "right-third"
        case leftTwoThirds = "left-two-thirds"
        case centerTwoThirds = "center-two-thirds"
        case rightTwoThirds = "right-two-thirds"
        case topThird = "top-third"
        case middleThird = "middle-third"
        case bottomThird = "bottom-third"
        case topTwoThirds = "top-two-thirds"
        case bottomTwoThirds = "bottom-two-thirds"
        case firstFourth = "first-fourth"
        case secondFourth = "second-fourth"
        case thirdFourth = "third-fourth"
        case lastFourth = "last-fourth"
        case leftThreeFourths = "left-three-fourths"
        case centerThreeFourths = "center-three-fourths"
        case rightThreeFourths = "right-three-fourths"
        case topLeftThird = "top-left-third"
        case topRightThird = "top-right-third"
        case bottomLeftThird = "bottom-left-third"
        case bottomRightThird = "bottom-right-third"
        case topLeftSixth = "top-left-sixth"
        case topCenterSixth = "top-center-sixth"
        case topRightSixth = "top-right-sixth"
        case bottomLeftSixth = "bottom-left-sixth"
        case bottomCenterSixth = "bottom-center-sixth"
        case bottomRightSixth = "bottom-right-sixth"
        case topLeftEighth = "top-left-eighth"
        case topCenterLeftEighth = "top-center-left-eighth"
        case topCenterRightEighth = "top-center-right-eighth"
        case topRightEighth = "top-right-eighth"
        case bottomLeftEighth = "bottom-left-eighth"
        case bottomCenterLeftEighth = "bottom-center-left-eighth"
        case bottomCenterRightEighth = "bottom-center-right-eighth"
        case bottomRightEighth = "bottom-right-eighth"
        case topLeftNinth = "top-left-ninth"
        case topCenterNinth = "top-center-ninth"
        case topRightNinth = "top-right-ninth"
        case middleLeftNinth = "middle-left-ninth"
        case middleCenterNinth = "middle-center-ninth"
        case middleRightNinth = "middle-right-ninth"
        case bottomLeftNinth = "bottom-left-ninth"
        case bottomCenterNinth = "bottom-center-ninth"
        case bottomRightNinth = "bottom-right-ninth"
        case topLeftTwelfth = "top-left-twelfth"
        case topCenterLeftTwelfth = "top-center-left-twelfth"
        case topCenterRightTwelfth = "top-center-right-twelfth"
        case topRightTwelfth = "top-right-twelfth"
        case middleLeftTwelfth = "middle-left-twelfth"
        case middleCenterLeftTwelfth = "middle-center-left-twelfth"
        case middleCenterRightTwelfth = "middle-center-right-twelfth"
        case middleRightTwelfth = "middle-right-twelfth"
        case bottomLeftTwelfth = "bottom-left-twelfth"
        case bottomCenterLeftTwelfth = "bottom-center-left-twelfth"
        case bottomCenterRightTwelfth = "bottom-center-right-twelfth"
        case bottomRightTwelfth = "bottom-right-twelfth"
        case topLeftSixteenth = "top-left-sixteenth"
        case topCenterLeftSixteenth = "top-center-left-sixteenth"
        case topCenterRightSixteenth = "top-center-right-sixteenth"
        case topRightSixteenth = "top-right-sixteenth"
        case upperMiddleLeftSixteenth = "upper-middle-left-sixteenth"
        case upperMiddleCenterLeftSixteenth = "upper-middle-center-left-sixteenth"
        case upperMiddleCenterRightSixteenth = "upper-middle-center-right-sixteenth"
        case upperMiddleRightSixteenth = "upper-middle-right-sixteenth"
        case lowerMiddleLeftSixteenth = "lower-middle-left-sixteenth"
        case lowerMiddleCenterLeftSixteenth = "lower-middle-center-left-sixteenth"
        case lowerMiddleCenterRightSixteenth = "lower-middle-center-right-sixteenth"
        case lowerMiddleRightSixteenth = "lower-middle-right-sixteenth"
        case bottomLeftSixteenth = "bottom-left-sixteenth"
        case bottomCenterLeftSixteenth = "bottom-center-left-sixteenth"
        case bottomCenterRightSixteenth = "bottom-center-right-sixteenth"
        case bottomRightSixteenth = "bottom-right-sixteenth"
        case firstVerticalSixth = "first-vertical-sixth"
        case secondVerticalSixth = "second-vertical-sixth"
        case thirdVerticalSixth = "third-vertical-sixth"
        case fourthVerticalSixth = "fourth-vertical-sixth"
        case fifthVerticalSixth = "fifth-vertical-sixth"
        case lastVerticalSixth = "last-vertical-sixth"
        case firstVerticalEighth = "first-vertical-eighth"
        case secondVerticalEighth = "second-vertical-eighth"
        case thirdVerticalEighth = "third-vertical-eighth"
        case fourthVerticalEighth = "fourth-vertical-eighth"
        case fifthVerticalEighth = "fifth-vertical-eighth"
        case sixthVerticalEighth = "sixth-vertical-eighth"
        case seventhVerticalEighth = "seventh-vertical-eighth"
        case lastVerticalEighth = "last-vertical-eighth"
        case maximize
        case almostMaximize = "almost-maximize"
        case maximizeWidth = "maximize-width"
        case maximizeHeight = "maximize-height"
        case todo
        case center
        case macOSCenter = "macos-center"
        case reasonableSize = "reasonable-size"
        case fill
        case doubleWidth = "double-width"
        case doubleHeight = "double-height"
        case halveWidth = "halve-width"
        case halveHeight = "halve-height"

        // --- [COMMAND]

        public var command: WindowCommand {
            let action: WindowAction =
                switch self {
                    case .leftHalf: .region(rect: WindowPlacement.leftHalf)
                    case .rightHalf: .region(rect: WindowPlacement.rightHalf)
                    case .topHalf: .region(rect: WindowPlacement.topHalf)
                    case .bottomHalf: .region(rect: WindowPlacement.bottomHalf)
                    case .centerHalf: Self.grid(4, 1, column: 1, row: 0, columnSpan: 2)
                    case .verticalCenterHalf: Self.grid(1, 4, column: 0, row: 1, rowSpan: 2)
                    case .topLeft: Self.grid(2, 2, column: 0, row: 0)
                    case .topRight: Self.grid(2, 2, column: 1, row: 0)
                    case .bottomLeft: Self.grid(2, 2, column: 0, row: 1)
                    case .bottomRight: Self.grid(2, 2, column: 1, row: 1)
                    case .leftThird: .region(rect: WindowPlacement.leftThird)
                    case .centerThird: .region(rect: WindowPlacement.centerThird)
                    case .rightThird: .region(rect: WindowPlacement.rightThird)
                    case .leftTwoThirds: .region(rect: WindowPlacement.leftTwoThirds)
                    case .centerTwoThirds: Self.grid(6, 1, column: 1, row: 0, columnSpan: 4)
                    case .rightTwoThirds: .region(rect: WindowPlacement.rightTwoThirds)
                    case .topThird: Self.grid(1, 3, column: 0, row: 0)
                    case .middleThird: Self.grid(1, 3, column: 0, row: 1)
                    case .bottomThird: Self.grid(1, 3, column: 0, row: 2)
                    case .topTwoThirds: Self.grid(1, 3, column: 0, row: 0, rowSpan: 2)
                    case .bottomTwoThirds: Self.grid(1, 3, column: 0, row: 1, rowSpan: 2)
                    case .firstFourth: Self.grid(4, 1, column: 0, row: 0)
                    case .secondFourth: Self.grid(4, 1, column: 1, row: 0)
                    case .thirdFourth: Self.grid(4, 1, column: 2, row: 0)
                    case .lastFourth: Self.grid(4, 1, column: 3, row: 0)
                    case .leftThreeFourths: Self.grid(4, 1, column: 0, row: 0, columnSpan: 3)
                    case .centerThreeFourths: Self.grid(8, 1, column: 1, row: 0, columnSpan: 6)
                    case .rightThreeFourths: Self.grid(4, 1, column: 1, row: 0, columnSpan: 3)
                    case .topLeftThird: Self.grid(3, 2, column: 0, row: 0, columnSpan: 2)
                    case .topRightThird: Self.grid(3, 2, column: 1, row: 0, columnSpan: 2)
                    case .bottomLeftThird: Self.grid(3, 2, column: 0, row: 1, columnSpan: 2)
                    case .bottomRightThird: Self.grid(3, 2, column: 1, row: 1, columnSpan: 2)
                    case .topLeftSixth: Self.grid(3, 2, column: 0, row: 0)
                    case .topCenterSixth: Self.grid(3, 2, column: 1, row: 0)
                    case .topRightSixth: Self.grid(3, 2, column: 2, row: 0)
                    case .bottomLeftSixth: Self.grid(3, 2, column: 0, row: 1)
                    case .bottomCenterSixth: Self.grid(3, 2, column: 1, row: 1)
                    case .bottomRightSixth: Self.grid(3, 2, column: 2, row: 1)
                    case .topLeftEighth: Self.grid(4, 2, column: 0, row: 0)
                    case .topCenterLeftEighth: Self.grid(4, 2, column: 1, row: 0)
                    case .topCenterRightEighth: Self.grid(4, 2, column: 2, row: 0)
                    case .topRightEighth: Self.grid(4, 2, column: 3, row: 0)
                    case .bottomLeftEighth: Self.grid(4, 2, column: 0, row: 1)
                    case .bottomCenterLeftEighth: Self.grid(4, 2, column: 1, row: 1)
                    case .bottomCenterRightEighth: Self.grid(4, 2, column: 2, row: 1)
                    case .bottomRightEighth: Self.grid(4, 2, column: 3, row: 1)
                    case .topLeftNinth: Self.grid(3, 3, column: 0, row: 0)
                    case .topCenterNinth: Self.grid(3, 3, column: 1, row: 0)
                    case .topRightNinth: Self.grid(3, 3, column: 2, row: 0)
                    case .middleLeftNinth: Self.grid(3, 3, column: 0, row: 1)
                    case .middleCenterNinth: Self.grid(3, 3, column: 1, row: 1)
                    case .middleRightNinth: Self.grid(3, 3, column: 2, row: 1)
                    case .bottomLeftNinth: Self.grid(3, 3, column: 0, row: 2)
                    case .bottomCenterNinth: Self.grid(3, 3, column: 1, row: 2)
                    case .bottomRightNinth: Self.grid(3, 3, column: 2, row: 2)
                    case .topLeftTwelfth: Self.grid(4, 3, column: 0, row: 0)
                    case .topCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 0)
                    case .topCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 0)
                    case .topRightTwelfth: Self.grid(4, 3, column: 3, row: 0)
                    case .middleLeftTwelfth: Self.grid(4, 3, column: 0, row: 1)
                    case .middleCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 1)
                    case .middleCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 1)
                    case .middleRightTwelfth: Self.grid(4, 3, column: 3, row: 1)
                    case .bottomLeftTwelfth: Self.grid(4, 3, column: 0, row: 2)
                    case .bottomCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 2)
                    case .bottomCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 2)
                    case .bottomRightTwelfth: Self.grid(4, 3, column: 3, row: 2)
                    case .topLeftSixteenth: Self.grid(4, 4, column: 0, row: 0)
                    case .topCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 0)
                    case .topCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 0)
                    case .topRightSixteenth: Self.grid(4, 4, column: 3, row: 0)
                    case .upperMiddleLeftSixteenth: Self.grid(4, 4, column: 0, row: 1)
                    case .upperMiddleCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 1)
                    case .upperMiddleCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 1)
                    case .upperMiddleRightSixteenth: Self.grid(4, 4, column: 3, row: 1)
                    case .lowerMiddleLeftSixteenth: Self.grid(4, 4, column: 0, row: 2)
                    case .lowerMiddleCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 2)
                    case .lowerMiddleCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 2)
                    case .lowerMiddleRightSixteenth: Self.grid(4, 4, column: 3, row: 2)
                    case .bottomLeftSixteenth: Self.grid(4, 4, column: 0, row: 3)
                    case .bottomCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 3)
                    case .bottomCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 3)
                    case .bottomRightSixteenth: Self.grid(4, 4, column: 3, row: 3)
                    case .firstVerticalSixth: Self.grid(6, 1, column: 0, row: 0)
                    case .secondVerticalSixth: Self.grid(6, 1, column: 1, row: 0)
                    case .thirdVerticalSixth: Self.grid(6, 1, column: 2, row: 0)
                    case .fourthVerticalSixth: Self.grid(6, 1, column: 3, row: 0)
                    case .fifthVerticalSixth: Self.grid(6, 1, column: 4, row: 0)
                    case .lastVerticalSixth: Self.grid(6, 1, column: 5, row: 0)
                    case .firstVerticalEighth: Self.grid(8, 1, column: 0, row: 0)
                    case .secondVerticalEighth: Self.grid(8, 1, column: 1, row: 0)
                    case .thirdVerticalEighth: Self.grid(8, 1, column: 2, row: 0)
                    case .fourthVerticalEighth: Self.grid(8, 1, column: 3, row: 0)
                    case .fifthVerticalEighth: Self.grid(8, 1, column: 4, row: 0)
                    case .sixthVerticalEighth: Self.grid(8, 1, column: 5, row: 0)
                    case .seventhVerticalEighth: Self.grid(8, 1, column: 6, row: 0)
                    case .lastVerticalEighth: Self.grid(8, 1, column: 7, row: 0)
                    case .maximize: .region(rect: WindowPlacement.maximize)
                    case .almostMaximize: .region(rect: WindowPlacement.almostMaximize)
                    case .maximizeWidth: .maximizeAxis(axis: .horizontal)
                    case .maximizeHeight: .maximizeAxis(axis: .vertical)
                    case .todo: .region(rect: WindowPlacement.todoSidebar)
                    case .center: .center(mode: .geometric)
                    case .macOSCenter: .center(mode: .macOS)
                    case .reasonableSize: .reasonableSize
                    case .fill: .fill(avoiding: [])
                    case .doubleWidth: .doubleAxis(axis: .horizontal)
                    case .doubleHeight: .doubleAxis(axis: .vertical)
                    case .halveWidth: .halveAxis(axis: .horizontal)
                    case .halveHeight: .halveAxis(axis: .vertical)
                }
            return .place(action: action)
        }

        private static func grid(
            _ columns: Int,
            _ rows: Int,
            column: Int,
            row: Int,
            columnSpan: Int = 1,
            rowSpan: Int = 1,
        ) -> WindowAction {
            .region(rect: WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row, columnSpan: columnSpan, rowSpan: rowSpan))
        }
    }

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
        return DisplayFrame.clampedRect(CGRect(origin: frame.origin, size: size), to: bounds)
    }

    public static func resolve(
        _ action: WindowAction,
        in bounds: CGRect,
        currentFrame: CGRect? = nil,
        initialFrame: CGRect? = nil,
        lastAppliedFrame: CGRect? = nil,
        padding: PlacementPadding = .zero,
        minimumSize: CGSize = CGSize(width: 100, height: 100),
        reasonableSizePolicy: ReasonableSizePolicy = .standard,
    ) -> Self? {
        let targetBounds =
            switch action {
                case .proportional(_, let target): target
                default: bounds
            }
        let usable = padding.outer.insetting(targetBounds)
        guard DisplayFrame.isUsableRect(usable) else { return nil }
        let anchor = (lastAppliedFrame ?? currentFrame).flatMap { rect in DisplayFrame.isUsableRect(rect) ? rect : nil }
        let centerGap = padding.skipInnerGapForCentering ? 0 : padding.windowGap
        let resolution: (frame: CGRect, preserveOrigin: Bool)? =
            switch action {
                case .region(let unit):
                    (applyInnerGaps(DisplayFrame.denormalizedRect(unit, within: usable), unit: unit, gap: padding.windowGap), false)
                case .snapRegion(let unit):
                    (applyInnerGaps(DisplayFrame.denormalizedRect(unit, within: usable), unit: unit, gap: padding.windowGap), true)
                case .sized(let width, let height, let customAnchor):
                    (anchoredRect(size: CGSize(width: width, height: height), anchor: customAnchor, in: usable, centerGap: centerGap), false)
                case .aligned(let size, let point, let align):
                    (alignedRect(size: size, at: point, alignment: align, in: usable), false)
                case .custom(let placement):
                    resolveCustom(placement, in: usable, currentFrame: currentFrame, initialFrame: initialFrame, centerGap: centerGap).map { rect in (rect, false) }
                case .center(let mode):
                    currentFrame.map { current in (centerRect(size: current.size, mode: mode, in: usable, gap: centerGap), false) }
                case .reasonableSize:
                    (
                        centerRect(
                            size: CGSize(
                                width: min(usable.width * reasonableSizePolicy.ratio, reasonableSizePolicy.maximumSize.width),
                                height: min(usable.height * reasonableSizePolicy.ratio, reasonableSizePolicy.maximumSize.height),
                            ),
                            mode: .geometric,
                            in: usable,
                            gap: centerGap,
                        ), false,
                    )
                case .maximizeAxis(let axis):
                    currentFrame.map { current in (maximizeAxisRect(axis, current: current, in: usable, gap: padding.windowGap), false) }
                case .move(let delta):
                    anchor.map { current in (DisplayFrame.clampedRect(current.offsetBy(dx: delta.dx, dy: delta.dy), to: usable), false) }
                case .resize(let edges, let delta, let pinThreshold):
                    anchor.map { current in (resizeEdges(edges, delta: delta, on: current, in: usable, pinThreshold: pinThreshold, minSize: minimumSize), false) }
                case .adjustSize(let axis, let delta, let pinThreshold):
                    anchor.map { current in (adjustAxis(axis, delta: delta, on: current, in: usable, pinThreshold: pinThreshold, minSize: minimumSize), false) }
                case .scaleUniform(let factor, let minWidth, let minHeight):
                    anchor.map { current in (scaleRect(current, factor: factor, minSize: CGSize(width: minWidth, height: minHeight), in: usable), false) }
                case .doubleAxis(let axis):
                    anchor.map { current in (multiplyAxis(axis, factor: 2, on: current, in: usable, minSize: minimumSize), false) }
                case .halveAxis(let axis):
                    anchor.map { current in (multiplyAxis(axis, factor: 0.5, on: current, in: usable, minSize: minimumSize), false) }
                case .proportional(let source, _):
                    currentFrame.flatMap { current in
                        let insetSource = padding.outer.insetting(source)
                        guard DisplayFrame.isUsableRect(insetSource) else { return nil }
                        let normalized = DisplayFrame.normalizedRect(current, within: insetSource)
                        return (DisplayFrame.clampedRect(DisplayFrame.denormalizedRect(normalized, within: usable), to: usable), false)
                    }
                case .fill(let obstacles):
                    largestEmptyRect(in: usable, avoiding: obstacles, gap: padding.windowGap, minSize: minimumSize).map { rect in (rect, false) }
            }
        guard let resolution, DisplayFrame.isUsableRect(resolution.frame) else { return nil }
        let normalized = DisplayFrame.normalizedRect(resolution.frame, within: targetBounds)
        return Self(
            action: action,
            frame: resolution.frame,
            normalizedFrame: normalized,
            bounds: targetBounds,
            preservesOriginOnAccept: resolution.preserveOrigin,
        )
    }

    // --- [RECT_CALCULATION]

    private static func applyInnerGaps(_ rect: CGRect, unit: CGRect, gap: Double) -> CGRect {
        guard gap > 0 else { return rect }
        let halfGap = gap / 2
        return PaddingInsets(
            top: unit.minY > 0 ? halfGap : 0,
            bottom: unit.maxY < 1 - CGFloat.ulpOfOne ? halfGap : 0,
            left: unit.minX > 0 ? halfGap : 0,
            right: unit.maxX < 1 - CGFloat.ulpOfOne ? halfGap : 0,
        ).insetting(rect, minimumSize: CGSize(width: 1, height: 1))
    }

    private static func centerRect(size: CGSize, mode: CenterMode, in bounds: CGRect, gap: Double = 0) -> CGRect {
        let clamped = clampedSize(size, in: bounds, gap: gap)
        let clampedW = clamped.width
        let clampedH = clamped.height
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

    private static func maximizeAxisRect(_ axis: LayoutAxis, current: CGRect, in bounds: CGRect, gap: Double) -> CGRect {
        let inset = max(0, gap) / 2
        let frame =
            switch axis {
                case .horizontal:
                    CGRect(x: bounds.midX - max(1, bounds.width - 2 * inset) / 2, y: current.minY, width: max(1, bounds.width - 2 * inset), height: current.height)
                case .vertical:
                    CGRect(x: current.minX, y: bounds.midY - max(1, bounds.height - 2 * inset) / 2, width: current.width, height: max(1, bounds.height - 2 * inset))
            }
        return DisplayFrame.clampedRect(frame, to: bounds)
    }

    private static func anchoredRect(size: CGSize, anchor: CustomAnchor, in bounds: CGRect, centerGap: Double) -> CGRect {
        let gap: Double =
            switch anchor {
                case .center, .macOSCenter: centerGap
                case .topLeading, .top, .topTrailing, .leading, .trailing, .bottomLeading, .bottom, .bottomTrailing: 0
            }
        let clamped = clampedSize(size, in: bounds, gap: gap)
        let width = clamped.width
        let height = clamped.height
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
                case .macOSCenter: centerRect(size: clamped, mode: .macOS, in: bounds).minY
            }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func alignedRect(size: CGSize, at point: CGPoint, alignment: CGPoint, in bounds: CGRect) -> CGRect {
        let clamped = clampedSize(size, in: bounds)
        let origin = CGPoint(x: point.x - clamped.width * alignment.x, y: point.y - clamped.height * alignment.y)
        return DisplayFrame.clampedRect(CGRect(origin: origin, size: clamped), to: bounds)
    }

    private static func clampedSize(_ size: CGSize, in bounds: CGRect, gap: Double = 0) -> CGSize {
        CGSize(
            width: min(bounds.width, max(1, min(size.width, bounds.width) - max(0, gap))),
            height: min(bounds.height, max(1, min(size.height, bounds.height) - max(0, gap))),
        )
    }

    private static func resolveCustom(_ custom: CustomPlacement, in bounds: CGRect, currentFrame: CGRect?, initialFrame: CGRect?, centerGap: Double) -> CGRect? {
        let size: CGSize? =
            switch custom.sizeMode {
                case .fixed(let measurement):
                    switch custom.unit {
                        case .points: measurement
                        case .percentage: CGSize(width: bounds.width * (measurement.width / 100), height: bounds.height * (measurement.height / 100))
                    }
                case .preserve: currentFrame?.size
                case .initial: initialFrame?.size
            }
        guard let size else { return nil }
        switch custom.positionMode {
            case .anchor(let anchor):
                return anchoredRect(size: size, anchor: anchor, in: bounds, centerGap: centerGap)
            case .coordinates(let point):
                let origin: CGPoint =
                    switch custom.unit {
                        case .points: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
                        case .percentage: CGPoint(x: bounds.minX + bounds.width * (point.x / 100), y: bounds.minY + bounds.height * (point.y / 100))
                    }
                return DisplayFrame.clampedRect(CGRect(origin: origin, size: clampedSize(size, in: bounds)), to: bounds)
        }
    }

    private static func resizeEdges(_ edges: Set<LayoutEdge>, delta: CGVector, on rect: CGRect, in bounds: CGRect, pinThreshold: Double, minSize: CGSize) -> CGRect {
        let x = resizedSpan(
            rect.minX...rect.maxX,
            within: bounds.minX...bounds.maxX,
            moving: (edges.contains(.minX), edges.contains(.maxX)),
            delta: delta.dx,
            pinThreshold: pinThreshold,
            minimum: minSize.width,
        )
        let y = resizedSpan(
            rect.minY...rect.maxY,
            within: bounds.minY...bounds.maxY,
            moving: (edges.contains(.minY), edges.contains(.maxY)),
            delta: delta.dy,
            pinThreshold: pinThreshold,
            minimum: minSize.height,
        )
        return CGRect(x: x.origin, y: y.origin, width: x.length, height: y.length)
    }

    private static func resizedSpan(
        _ span: ClosedRange<CGFloat>,
        within bounds: ClosedRange<CGFloat>,
        moving: (lower: Bool, upper: Bool),
        delta: Double,
        pinThreshold: Double,
        minimum: Double,
    ) -> (origin: CGFloat, length: CGFloat) {
        let lower = bounds.lowerBound
        let upper = bounds.upperBound
        let minLength = min(max(1, CGFloat(minimum)), upper - lower)
        let start = moving.lower ? span.lowerBound + delta : abs(span.lowerBound - lower) <= pinThreshold ? lower : span.lowerBound
        let end = moving.upper ? span.upperBound + delta : abs(span.upperBound - upper) <= pinThreshold ? upper : span.upperBound
        let fixedEnd = min(max(lower + minLength, end), upper)
        let fixedStart = max(lower, min(upper - minLength, start))
        let clampedStart = max(lower, min(fixedEnd - minLength, start))
        let clampedEnd = min(upper, max(fixedStart + minLength, end))
        let length = min(upper - lower, max(minLength, end - start))
        return switch moving {
            case (true, false): (clampedStart, fixedEnd - clampedStart)
            case (false, true): (fixedStart, clampedEnd - fixedStart)
            case (true, true), (false, false): (min(max(start, lower), upper - length), length)
        }
    }

    private static func adjustAxis(_ axis: LayoutAxis, delta: Double, on rect: CGRect, in bounds: CGRect, pinThreshold: Double, minSize: CGSize) -> CGRect {
        switch axis {
            case .horizontal:
                let touchingLeft = abs(rect.minX - bounds.minX) <= pinThreshold
                let touchingRight = abs(rect.maxX - bounds.maxX) <= pinThreshold
                let targetW = min(bounds.width, max(minSize.width, rect.width + delta))
                return switch (touchingLeft, touchingRight) {
                    case (true, false):
                        resizeEdges([.maxX], delta: CGVector(dx: delta, dy: 0), on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                    case (false, true):
                        resizeEdges([.minX], delta: CGVector(dx: -delta, dy: 0), on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                    case (true, true), (false, false):
                        DisplayFrame.clampedRect(CGRect(x: rect.midX - targetW / 2, y: rect.minY, width: targetW, height: rect.height), to: bounds)
                }
            case .vertical:
                let touchingTop = abs(rect.minY - bounds.minY) <= pinThreshold
                let touchingBottom = abs(rect.maxY - bounds.maxY) <= pinThreshold
                let targetH = min(bounds.height, max(minSize.height, rect.height + delta))
                return switch (touchingTop, touchingBottom) {
                    case (true, false):
                        resizeEdges([.maxY], delta: CGVector(dx: 0, dy: delta), on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                    case (false, true):
                        resizeEdges([.minY], delta: CGVector(dx: 0, dy: -delta), on: rect, in: bounds, pinThreshold: pinThreshold, minSize: minSize)
                    case (true, true), (false, false):
                        DisplayFrame.clampedRect(CGRect(x: rect.minX, y: rect.midY - targetH / 2, width: rect.width, height: targetH), to: bounds)
                }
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
        guard bounds.width >= minSize.width, bounds.height >= minSize.height else { return nil }
        let clipped =
            obstacles
            .filter(DisplayFrame.isUsableRect)
            .map { obstacle in obstacle.insetBy(dx: -max(0, gap), dy: -max(0, gap)).intersection(bounds) }
            .filter(DisplayFrame.isUsableRect)
        guard !clipped.isEmpty else { return bounds }
        let xs = Array(Set([bounds.minX, bounds.maxX] + clipped.flatMap { rect in [rect.minX, rect.maxX] })).sorted()
        let ys = Array(Set([bounds.minY, bounds.maxY] + clipped.flatMap { rect in [rect.minY, rect.maxY] })).sorted()
        let xIndices = Dictionary(uniqueKeysWithValues: zip(xs, xs.indices))
        let indexed = clipped.compactMap { rect -> (start: Int, end: Int, top: CGFloat, bottom: CGFloat)? in
            guard let start = xIndices[rect.minX], let end = xIndices[rect.maxX] else { return nil }
            return (
                start: start,
                end: end,
                top: rect.minY,
                bottom: rect.maxY,
            )
        }
        let initial = (tops: Array(repeating: bounds.minY, count: xs.count - 1), best: CGRect?.none)
        return zip(ys, ys.dropFirst()).reduce(into: initial) { state, row in
            let (top, bottom) = row
            let changes = indexed.lazy.filter { obstacle in obstacle.top < bottom && obstacle.bottom > top }
                .reduce(into: Array(repeating: 0, count: xs.count)) { changes, obstacle in
                    changes[obstacle.start] += 1
                    changes[obstacle.end] -= 1
                }
            let coverage = changes.dropLast().reduce(into: (active: 0, counts: [Int]())) { state, change in
                state.active += change
                state.counts.append(state.active)
            }.counts
            state.tops = zip(state.tops, coverage).map { previous, active in active == 0 ? previous : bottom }
            state.best = bestHistogramRect(xs: xs, tops: state.tops, bottom: bottom, minimumSize: minSize, best: state.best)
        }.best
    }

    private static func bestHistogramRect(xs: [CGFloat], tops: [CGFloat], bottom: CGFloat, minimumSize: CGSize, best: CGRect?) -> CGRect? {
        let initial = (stack: [(start: Int, top: CGFloat)](), best: best)
        return (tops + [bottom]).enumerated().reduce(into: initial) { state, bar in
            let (index, top) = bar
            let popped = state.stack.reversed().lazy.prefix(while: { prior in prior.top < top }).reduce(
                (count: 0, start: index, best: state.best)
            ) { result, prior in
                let width = xs[index] - xs[prior.start]
                let height = bottom - prior.top
                let candidate = CGRect(x: xs[prior.start], y: prior.top, width: width, height: height)
                let best =
                    width >= minimumSize.width && height >= minimumSize.height
                    ? preferredRect(result.best, candidate)
                    : result.best
                return (result.count + 1, prior.start, best)
            }
            state.best = popped.best
            state.stack.removeLast(popped.count)
            guard top < bottom, state.stack.last?.top != top else { return }
            state.stack.append((popped.start, top))
        }.best
    }

    private static func preferredRect(_ best: CGRect?, _ candidate: CGRect) -> CGRect {
        guard let best else { return candidate }
        let bestRank = (best.width * best.height, -best.minX, -best.maxX, -best.minY, -best.maxY)
        let candidateRank = (candidate.width * candidate.height, -candidate.minX, -candidate.maxX, -candidate.minY, -candidate.maxY)
        return bestRank < candidateRank ? candidate : best
    }
}
