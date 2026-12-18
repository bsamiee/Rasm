public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct RulerDialMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var defaultTickSpacing: CGFloat?
    public var breadth: CGFloat?
    public var tickPadding: CGFloat?
    public var majorTickDepthRatio: CGFloat
    public var minorTickDepthRatio: CGFloat
    public var tickWidthMultiplier: CGFloat
    public var detentWidthMultiplier: CGFloat
    public var needleWidthMultiplier: CGFloat
    public var needleInsetRatio: CGFloat

    public init(
        defaultTickSpacing: CGFloat? = nil, breadth: CGFloat? = nil, tickPadding: CGFloat? = nil, majorTickDepthRatio: CGFloat = 0.5, minorTickDepthRatio: CGFloat = 0.25,
        tickWidthMultiplier: CGFloat = 1, detentWidthMultiplier: CGFloat = 2, needleWidthMultiplier: CGFloat = 2, needleInsetRatio: CGFloat = 0.5
    ) {
        self.defaultTickSpacing = defaultTickSpacing.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.breadth = breadth.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.tickPadding = tickPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.majorTickDepthRatio = majorTickDepthRatio.isFinite ? min(max(majorTickDepthRatio, 0), 1) : 0.5
        self.minorTickDepthRatio = minorTickDepthRatio.isFinite ? min(max(minorTickDepthRatio, 0), 1) : 0.25
        self.tickWidthMultiplier = tickWidthMultiplier.isFinite && tickWidthMultiplier > 0 ? tickWidthMultiplier : 1
        self.detentWidthMultiplier = detentWidthMultiplier.isFinite && detentWidthMultiplier > 0 ? detentWidthMultiplier : 2
        self.needleWidthMultiplier = needleWidthMultiplier.isFinite && needleWidthMultiplier > 0 ? needleWidthMultiplier : 2
        self.needleInsetRatio = needleInsetRatio.isFinite ? min(max(needleInsetRatio, 0), 1) : 0.5
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var rulerDialMetrics = RulerDialMetrics.standard }

extension View { public func rulerDialMetrics(_ metrics: RulerDialMetrics) -> some View { environment(\.rulerDialMetrics, metrics) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RulerDial: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var value: Double
    private let scale: NumericScale
    private let axis: Axis
    private let majorTickStride: Int
    private let requestedSpacing: CGFloat?
    private let format: FloatingPointFormatStyle<Double>
    private let commitPolicy: NumericCommitPolicy
    private let hapticPolicy: NumericHapticPolicy
    private let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.rulerDialMetrics) private var metrics
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.hapticGate) private var hapticGate
    @FocusState private var isFocused: Bool
    @State private var lastHapticMark: Double?
    @State private var previewEdit: (origin: Double, current: Double)?

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale, axis: Axis = .horizontal, majorTickStride: Int = 5, tickSpacing: CGFloat? = nil,
        commitPolicy: NumericCommitPolicy = .continuous, hapticPolicy: NumericHapticPolicy = .detents, format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.title = title
        _value = value
        self.scale = scale
        self.axis = axis
        self.majorTickStride = max(1, majorTickStride)
        requestedSpacing = tickSpacing.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.commitPolicy = commitPolicy
        self.hapticPolicy = hapticPolicy
        self.format = format
        self.onEditingChanged = onEditingChanged
    }

    private var tickSpacing: CGFloat { max(pixelLength, requestedSpacing ?? metrics.defaultTickSpacing ?? (theme.spacing.sm + theme.spacing.xxs)) }

    // --- [BODY]

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let activeValue = commitPolicy == .onEnd ? (previewEdit?.current ?? value) : value
        let clamped = scale.clamp(activeValue)
        let readout = Text(verbatim: scale.formatted(clamped, as: format))
        let horizontal = axis == .horizontal
        let breadth = metrics.breadth ?? (theme.spacing.xl + 2 * theme.spacing.sm)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text(title).font(theme.typography.callout).foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)

                Spacer(minLength: theme.spacing.xs)

                readout.font(theme.typography.code).monospacedDigit().foregroundStyle(theme.colors.primary)
            }.accessibilityHidden(true)

            Canvas { context, size in drawTicks(in: context, size: size, currentValue: clamped, palette: resolved) }.frame(
                minWidth: breadth, maxWidth: horizontal ? .infinity : breadth, minHeight: breadth, maxHeight: horizontal ? breadth : .infinity
            ).surface(.control(), in: shape).accessibilityElement(children: .ignore).accessibilityLabel(Text(title)).accessibilityValue(readout).focusVisibleRing(isFocused: isFocused, in: shape)
                .focusable(isEnabled).focused($isFocused).focusEffectDisabled().valueScrubbing(
                    Binding(
                        get: { commitPolicy == .onEnd ? (previewEdit?.current ?? value) : value },
                        set: { updated, transaction in
                            switch commitPolicy {
                            case .continuous: $value.transaction(transaction).wrappedValue = updated
                            case .onEnd: previewEdit = (previewEdit?.origin ?? value, updated)
                            }
                            let mark = hapticMark(for: scale.clamp(updated))
                            switch (mark, lastHapticMark) {
                            case (let next?, let previous?) where previous != next:
                                lastHapticMark = next
                                _ = (hapticGate ?? .shared).trigger(policy: motionPolicy)
                            case (let next?, nil):
                                lastHapticMark = next
                                _ = (hapticGate ?? .shared).trigger(policy: motionPolicy)
                            case (nil, _): lastHapticMark = nil
                            default: ()
                            }
                        }), scale: scale, axis: axis, pointsPerStep: tickSpacing,
                    onEditingChanged: { editing in
                        switch editing {
                        case true:
                            previewEdit = commitPolicy == .onEnd ? (value, value) : nil
                            lastHapticMark = hapticMark(for: scale.clamp(value))
                        case false:
                            switch previewEdit.take() {
                            case let draft? where commitPolicy == .onEnd && draft.current.bitPattern != draft.origin.bitPattern:
                                value = draft.current
                            default: ()
                            }
                            lastHapticMark = nil
                        }
                        onEditingChanged?(editing)
                    })
        }
    }

    // --- [RENDERING]

    private func hapticMark(for value: Double) -> Double? {
        switch hapticPolicy {
        case .disabled: nil
        case .endpoints:
            switch (scale.boundedRange, scale.neutralDetent) {
            case (let limits?, _) where value == limits.lowerBound || value == limits.upperBound: value
            case (_, let detent?) where value == detent.value: detent.value
            default: nil
            }
        case .detents: closestMark(to: value)
        }
    }

    private func closestMark(to value: Double) -> Double {
        let coordinate = (value - scale.origin) / scale.increment
        let gridMark = scale.step.flatMap { _ in scale.nearestTick(to: value) } ?? scale.clamp(scale.origin.addingProduct(coordinate.rounded(), scale.increment))
        return scale.neutralDetent.map { abs($0.value - value) < abs(gridMark - value) ? $0.value : gridMark } ?? gridMark
    }

    private func drawTicks(in context: GraphicsContext, size: CGSize, currentValue: Double, palette: ResolvedPalette) {
        let length = axis == .horizontal ? size.width : size.height
        let breadth = axis == .horizontal ? size.height : size.width
        let centerCoord = length * 0.5
        let halfVisibleSteps = Int(exactly: ceil(length / (2 * tickSpacing))).map { min($0, Int.max / 2 - 1) + 1 } ?? 0
        let origin = scale.origin
        let increment = scale.increment
        let centerIndex = (currentValue - origin) / increment
        let baseTick = centerIndex.rounded()
        let sign = axis == .horizontal ? ValueScrubbingMath.directionalSign(axis: axis, layoutDirection: layoutDirection) : -1
        let padding = metrics.tickPadding ?? theme.spacing.xs
        let end = breadth - padding

        func snapToPixel(_ value: CGFloat) -> CGFloat { pixelLength > 0 ? (value / pixelLength).rounded() * pixelLength : value }

        func segment(along position: CGFloat, from start: CGFloat, to end: CGFloat) -> Path {
            var path = Path()
            switch axis {
            case .horizontal:
                path.move(to: CGPoint(x: position, y: start))
                path.addLine(to: CGPoint(x: position, y: end))
            case .vertical:
                path.move(to: CGPoint(x: start, y: position))
                path.addLine(to: CGPoint(x: end, y: position))
            }
            return path
        }

        func drawMark(at value: Double, depth: CGFloat, role: Palette.Role, width: CGFloat) {
            let along = snapToPixel(centerCoord + CGFloat((value - currentValue) / increment * sign) * tickSpacing)
            switch along {
            case 0...length:
                let tickPath = segment(along: along, from: max(padding, end - depth), to: end)
                context.stroke(tickPath, with: .color(palette[isEnabled ? role : .disabled].swiftUIColor), lineWidth: width * pixelLength)
            default: ()
            }
        }

        let offsets = length > 0 && breadth > 0 && baseTick.isFinite ? -halfVisibleSteps...halfVisibleSteps : nil
        switch offsets {
        case let range?:
            range.forEach { offset in
                let index = baseTick + Double(offset)
                let candidate = scale.step == nil ? origin.addingProduct(index, increment) : scale.tick(at: index)
                let major = index.truncatingRemainder(dividingBy: Double(majorTickStride)) == 0
                switch candidate {
                case let tick? where tick != scale.neutralDetent?.value && (scale.boundedRange?.contains(tick) ?? tick.isFinite):
                    drawMark(at: tick, depth: breadth * (major ? metrics.majorTickDepthRatio : metrics.minorTickDepthRatio), role: major ? .secondary : .muted, width: metrics.tickWidthMultiplier)
                case .some, nil: ()
                }
            }
        case nil: ()
        }
        switch scale.neutralDetent {
        case let detent?: drawMark(at: detent.value, depth: breadth, role: .accent, width: metrics.detentWidthMultiplier)
        case nil: ()
        }
        let needlePos = snapToPixel(centerCoord)
        let needleInset = padding * metrics.needleInsetRatio
        let needle = segment(along: needlePos, from: needleInset, to: breadth - needleInset)
        context.stroke(needle, with: .color(palette[isEnabled ? .accent : .disabled].swiftUIColor), lineWidth: metrics.needleWidthMultiplier * pixelLength)
    }
}
