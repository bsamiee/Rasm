internal import Algorithms
public import Color
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialMenuStyle: Equatable, Sendable {
    public enum Targeting: Hashable, Sendable {
        case sector
        case nearest(within: CGFloat = .infinity, skippingDisabled: Bool = true)
    }

    public enum SubmenuLayout: Hashable, Sendable {
        case sector
        case concentric
    }

    public enum Commit: Hashable, Codable, Sendable {
        case release(latchWithoutTravel: Bool = false)
        case click
    }

    public enum Presentation: Hashable, Sendable {
        case preview
        case editor
        case pointer
    }

    public var layoutDirection: LayoutDirection?
    public var sectors: Sectors = .init()
    public var metrics: Metrics = .init(slotRadius: 85, center: 24)
    public var targeting: Targeting = .nearest(skippingDisabled: false)
    public var submenu: SubmenuLayout = .concentric
    public var commit: Commit = .release(latchWithoutTravel: true)
    public var parentPreference: CGFloat = 0.3
    public var dragThreshold: CGFloat = 4
    public var dragDistance: CGFloat?
    public var pointsPerStep: CGFloat?
    public var margin: CGFloat = 80
    public var previewDiameter: CGFloat = 190
    public var editorDiameter: CGFloat = 230
    public var slotDiameter: CGFloat = 36
    public var symbolSize: CGFloat = 15
    public var centerSymbol: SystemSymbol? = SystemSymbol("cursorarrow")
    public var submenuSymbol: SystemSymbol = SystemSymbol("menucard")
    public var arrangeSymbol: SystemSymbol = SystemSymbol("line.3.horizontal")
    public var removeSymbol: SystemSymbol = SystemSymbol("minus.circle")
    public var addSymbol: SystemSymbol = SystemSymbol("plus")
    public var centerScale: NumericScale = NumericScale(in: 8...60, step: 2)
    public var centerSymbolSize: CGFloat = 13
    public var minimumCenterDiameter: CGFloat?
    public var centerRadiusMultiplier: CGFloat = 1.45
    public var centerSurface: SurfaceStyle.Tier?
    public var centerCorners: CornerRadii.Tier = .capsule
    public var itemCorners: CornerRadii.Tier = .capsule
    public var highlightScale: CGFloat = 1
    public var highlight: Motion.Timing = .micro
    public var entrance: Motion.Timing = .snappy
    public var transition: SurfaceTransitionConfiguration = .init(openDuration: 0.15, closeDuration: 0.14)
    public var lineWidth: CGFloat?
    public var dash: [CGFloat] = [3, 3]
    public var pointerDash: [CGFloat] = []
    public var surface: SurfaceStyle.Tier? = .panel
    public var previewSurface: SurfaceStyle.Tier?
    public var outline: SolvedColorScheme.Role = .borderSubtle
    public var fill: StateValue<SolvedColorScheme.Role> = StateValue(.surface, [.hovered: .primary, .selected: .primary])
    public var ink: StateValue<SolvedColorScheme.Role> = StateValue(.primary, [.hovered: .panel, .selected: .panel])
    public var levelWidth: CGFloat = 2
    public var levelStart: Angle = .degrees(-90)
    public var minimumLabelScale: CGFloat = 0.7
    public var labelSpacing: CGFloat = 4
    public var labelCorners: CornerRadii.Tier = .capsule
    public var labelText: Typography.Role = .caption
    public var labelPadding: EdgeInsets = EdgeInsets(top: 1, leading: 7, bottom: 1, trailing: 7)

    func radius(for presentation: Presentation) -> CGFloat {
        let diameter: CGFloat? =
            switch presentation {
            case .preview: previewDiameter.positiveFinite
            case .editor: editorDiameter.positiveFinite
            case .pointer: nil
            }
        return diameter.map { $0 / 2 } ?? metrics.radius
    }
}

extension RadialMenuStyle {
    @MemberwiseInit(.public) public struct Ring: Hashable, Codable, Sendable {
        public let count: Int
        public let radii: ClosedRange<Double>
        public var start: Angle = .zero
        public var sweep: Angle = .degrees(360)

        fileprivate var isUsable: Bool {
            count > 0 && radii.lowerBound >= 0 && radii.upperBound.isFinite && radii.upperBound > radii.lowerBound && start.radians.isFinite && sweep.radians.isFinite && sweep.radians != 0
        }
    }

    public struct Metrics: Hashable, Codable, Sendable {
        public static let standard = Self()

        public private(set) var outerRadius: Double
        public let innerRadius: Double
        public let slotRadiusFraction: Double
        public private(set) var deadzoneRadius: Double
        public private(set) var commitRadius: Double
        public private(set) var cancelRadius: Double
        public let ringStepWidth: Double
        public let rings: [Ring]
        public let cardinalBiasDegrees: Double
        public let antiSpinCutoffDegrees: Double
        public let originCrossingDegrees: Double
        public let swipeStepThreshold: Double
        public let magnifyStepThreshold: Double

        public init(
            outerRadius: Double? = nil, innerRadius: Double? = nil, deadzoneRadius: Double? = nil, commitRadius: Double? = nil, cancelRadius: Double? = nil, ringStepWidth: Double? = nil,
            rings: [Ring] = [], cardinalBiasDegrees: Double? = nil, antiSpinCutoffDegrees: Double? = nil, originCrossingDegrees: Double? = nil, swipeStepThreshold: Double? = nil,
            magnifyStepThreshold: Double? = nil, slotRadiusFraction: Double? = nil
        ) {
            let finite = { (value: Double?, fallback: Double) in value.flatMap { $0.isFinite ? $0 : nil } ?? fallback }
            self.slotRadiusFraction = min(1, max(0, finite(slotRadiusFraction, 0.5)))
            self.rings = rings.filter(\.isUsable)
            self.innerRadius = self.rings.lazy.map(\.radii.lowerBound).min() ?? max(0, finite(innerRadius, 34))
            self.deadzoneRadius = max(0, finite(deadzoneRadius, 18))
            self.commitRadius = max(0, finite(commitRadius, max(self.innerRadius, self.deadzoneRadius)))
            self.cancelRadius = min(self.commitRadius, max(0, finite(cancelRadius, self.deadzoneRadius)))
            self.outerRadius = max(1, self.rings.lazy.map(\.radii.upperBound).max() ?? finite(outerRadius, 110), self.innerRadius, self.deadzoneRadius, self.commitRadius)
            self.ringStepWidth = max(1, finite(ringStepWidth, 44))
            self.cardinalBiasDegrees = max(0, finite(cardinalBiasDegrees, 6))
            self.antiSpinCutoffDegrees = min(180, max(90, finite(antiSpinCutoffDegrees, 179)))
            self.originCrossingDegrees = min(180, max(90, finite(originCrossingDegrees, 150)))
            self.swipeStepThreshold = max(1, finite(swipeStepThreshold, 40))
            self.magnifyStepThreshold = max(0.01, finite(magnifyStepThreshold, 0.15))
        }

        public init(slotRadius: Double, center: Double? = nil) {
            self.init(outerRadius: 1.5 * slotRadius, innerRadius: slotRadius / 2, deadzoneRadius: center, commitRadius: center, cancelRadius: center, ringStepWidth: slotRadius, cardinalBiasDegrees: 0)
        }

        public var visibleSteps: Int { Int(exactly: ((outerRadius - innerRadius) / ringStepWidth).rounded(.up)) ?? 0 }
        public var radius: CGFloat { radius(in: rings.max { $0.radii.upperBound < $1.radii.upperBound }?.radii ?? innerRadius...outerRadius) }

        func radius(in band: ClosedRange<Double>) -> CGFloat { band.lowerBound + (band.upperBound - band.lowerBound) * slotRadiusFraction }

        func centered(within radius: Double) -> Self {
            var value = self
            let center = radius.nonnegativeFinite ?? deadzoneRadius
            (value.deadzoneRadius, value.commitRadius, value.cancelRadius) = (center, center, center)
            value.outerRadius = max(outerRadius, center)
            return value
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let field = { (key: CodingKeys) throws(any Error) -> Double? in try fields.decodeIfPresent(Double.self, forKey: key) }
            self = try Self(
                outerRadius: field(.outerRadius), innerRadius: field(.innerRadius), deadzoneRadius: field(.deadzoneRadius), commitRadius: field(.commitRadius), cancelRadius: field(.cancelRadius),
                ringStepWidth: field(.ringStepWidth), rings: fields.decodeIfPresent([Ring].self, forKey: .rings) ?? [], cardinalBiasDegrees: field(.cardinalBiasDegrees),
                antiSpinCutoffDegrees: field(.antiSpinCutoffDegrees), originCrossingDegrees: field(.originCrossingDegrees), swipeStepThreshold: field(.swipeStepThreshold),
                magnifyStepThreshold: field(.magnifyStepThreshold), slotRadiusFraction: field(.slotRadiusFraction))
        }

        public func origin(for cursor: CGPoint, in bounds: CGRect, fitting size: CGSize = .zero) -> CGPoint {
            let (x, y) = (max(outerRadius, size.width / 2), max(outerRadius, size.height / 2))
            return cursor.clamped(to: bounds.insetBy(dx: min(x, bounds.width / 2), dy: min(y, bounds.height / 2)))
        }

        public func sector(at index: Int, count: Int) -> (angle: Double, halfWidth: Double, band: ClosedRange<Double>, winding: Double) {
            let offsets = rings.lazy.reductions(0) { offset, ring in Int(clamping: Int128(offset) + Int128(ring.count)) }
            let slot = max(0, index)
            let assignment = zip(rings.indices, offsets).first { position, offset in position == rings.count - 1 || slot - offset < rings[position].count }
            let ring = assignment.map { rings[$0.0] } ?? Ring(count: count, radii: innerRadius...outerRadius)
            let offset = assignment?.1 ?? 0
            let capacity = assignment?.0 == rings.count - 1 ? max(ring.count, max(0, count) - offset) : ring.count
            let local = slot - offset
            let sweep = min(360, abs(ring.sweep.degrees))
            let winding: Double = ring.sweep.radians < 0 ? -1 : 1
            let width = capacity > 0 ? sweep / Double(capacity) : 0
            let center = ring.start.degrees + winding * (Double(local) + (sweep == 360 ? 0 : 0.5)) * width
            let stride = capacity / 4
            let position = sweep == 360 && capacity > 4 && capacity.isMultiple(of: 4) ? local % stride : nil
            let bias = min(cardinalBiasDegrees, width * 0.4)
            let leading = position == 1 ? bias : 0
            let trailing = position == stride - 1 ? bias : 0
            let shift = winding * (leading - trailing) / 2
            let halfWidth = position == 0 ? width / 2 + bias : (width - leading - trailing) / 2
            return (center + shift, halfWidth, ring.radii, winding)
        }
    }
}

extension RadialMenuStyle {
    @DefaultedCodable @MemberwiseInit(.public) public struct Sectors: Equatable, Sendable {
        public enum Labels: String, CaseIterable, Codable, Sendable {
            case hidden
            case symbols
            case symbolsAndTitle
        }

        public var size: CGSize = .zero
        public var cornerRadius: CGFloat = 40
        public var thickness: CGFloat = 22
        public var borderWidth: CGFloat? = nil
        public var rimIntensity: Float = 0.45
        public var rippleAmplitude: Float = 0.35
        public var rippleWidth: Float = 0.35
        public var rippleCyclesPerSecond: Float = 1
        public var tickStrength: Float = 0.35
        public var stepStrength: Float = 0.25
        public var pointerStrength: Float = 0.5
        public var pointerRadius: CGFloat? = nil
        public var pointerRadiusInPixels: CGFloat = 2
        public var glassThicknessRatio: Float = 0.25
        public var shade: Float = 0.5
        public var glassThickness: Float? = nil
        public var hdrBoost: Float = 0.15
        public var entryScale: Float = 0.84
        public var slotSpacing: CGFloat = 0
        public var slotCornerRadius: CGFloat = 0
        public var mergeDistance: CGFloat = 0
        public var glyphScaleRatio: CGFloat = 0.8
        public var previewLineWidth: CGFloat? = nil
        public var previewCornerRadius: CGFloat? = nil
        public var minimumTitleScale: CGFloat = 0.7
        public var fillRing: Bool = false
        public var labels: Labels = Labels.symbolsAndTitle

        public var clamped: Self {
            func lengths<each Metric: BinaryFloatingPoint>(_ values: repeat each Metric) -> (repeat each Metric) { (repeat ((each values).nonnegativeFinite ?? 0)) }
            var value = self
            value.size = size.isPositiveFinite ? size : .zero
            (value.cornerRadius, value.thickness, value.rimIntensity, value.rippleAmplitude, value.rippleCyclesPerSecond, value.hdrBoost, value.glyphScaleRatio) = lengths(
                cornerRadius, thickness, rimIntensity, rippleAmplitude, rippleCyclesPerSecond, hdrBoost, glyphScaleRatio)
            value.rippleWidth = min(0.5, rippleWidth.nonnegativeFinite ?? 0)
            value.tickStrength = tickStrength.unitFraction ?? 0
            value.stepStrength = stepStrength.unitFraction ?? 0
            value.pointerStrength = pointerStrength.unitFraction ?? 0
            value.shade = shade.unitFraction ?? 0
            value.previewLineWidth = previewLineWidth?.nonnegativeFinite
            value.previewCornerRadius = previewCornerRadius?.nonnegativeFinite
            value.borderWidth = borderWidth?.nonnegativeFinite
            value.entryScale = entryScale.unitFraction ?? 1
            value.minimumTitleScale = minimumTitleScale.unitFraction ?? 1
            value.pointerRadius = pointerRadius?.nonnegativeFinite
            (value.pointerRadiusInPixels, value.glassThicknessRatio) = lengths(pointerRadiusInPixels, glassThicknessRatio)
            value.glassThickness = glassThickness?.nonnegativeFinite
            (value.slotSpacing, value.slotCornerRadius, value.mergeDistance) = lengths(slotSpacing, slotCornerRadius, mergeDistance)
            return value
        }

        public func pointerRadius(pixelLength: CGFloat) -> CGFloat { pointerRadius ?? pointerRadiusInPixels * (borderWidth ?? pixelLength) }
    }
}
