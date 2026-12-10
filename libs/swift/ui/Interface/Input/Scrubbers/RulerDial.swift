internal import Appearance
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RulerDial: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var value: Double
    private let scale: NumericScale
    private let axis: Axis
    private let majorTickStride: Int
    private let tickSpacing: CGFloat
    private let format: FloatingPointFormatStyle<Double>
    private let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var isFocused: Bool
    @State private var lastHapticTickIndex: Double?

    public init(
        _ title: LocalizedStringResource,
        value: Binding<Double>,
        scale: NumericScale,
        axis: Axis = .horizontal,
        majorTickStride: Int = 5,
        tickSpacing: CGFloat = 10,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) {
        self.title = title
        _value = value
        self.scale = scale
        self.axis = axis
        self.majorTickStride = max(2, majorTickStride)
        self.tickSpacing = tickSpacing.isFinite ? max(4, tickSpacing) : 10
        self.format = format
        self.onEditingChanged = onEditingChanged
    }

    private var stepSize: Double {
        scale.step ?? scale.span.map { max($0 / 100, Double.leastNonzeroMagnitude) } ?? 1
    }

    // --- [BODY]

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let clamped = scale.clamp(value)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                Text(title)
                    .font(theme.typography.callout)
                    .foregroundStyle(isEnabled ? theme.colors.primary : theme.colors.disabled)

                Spacer(minLength: theme.spacing.xs)

                Text(clamped, format: format)
                    .font(theme.typography.code)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.primary)
            }

            Canvas { context, size in
                drawTicks(in: context, size: size, currentValue: clamped, palette: resolved)
            }
            .frame(
                minWidth: axis == .horizontal ? 120 : 40,
                idealHeight: axis == .horizontal ? 38 : 140,
                maxHeight: axis == .horizontal ? 38 : .infinity,
            )
            .surface(.control(), in: shape)
            .valueScrubbing(
                Binding(
                    get: { value },
                    set: { updated in
                        value = updated
                        let index = tickIndex(for: scale.clamp(updated))
                        if let previous = lastHapticTickIndex, previous != index {
                            lastHapticTickIndex = index
                            _ = HapticGate.shared.trigger(.alignment, policy: motionPolicy)
                        }
                    },
                ),
                scale: scale,
                axis: axis,
                pointsPerStep: tickSpacing,
                onEditingChanged: { editing in
                    lastHapticTickIndex = editing ? tickIndex(for: scale.clamp(value)) : nil
                    onEditingChanged?(editing)
                },
            )
            .focusVisibleRing(isFocused: isFocused)
            .focusable(isEnabled)
            .focused($isFocused)
            .focusEffectDisabled()
        }
        .trackFocusModality()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(clamped, format: format))
    }

    // --- [RENDERING]

    private func tickIndex(for value: Double) -> Double {
        (scale.coordinate(of: value) ?? ((value - (scale.boundedRange?.lowerBound ?? 0)) / stepSize)).rounded()
    }

    private func drawTicks(
        in context: GraphicsContext,
        size: CGSize,
        currentValue: Double,
        palette: ResolvedPalette,
    ) {
        let length = axis == .horizontal ? size.width : size.height
        let breadth = axis == .horizontal ? size.height : size.width
        guard length > 0, breadth > 0, stepSize > 0 else { return }

        let centerCoord = length * 0.5
        let halfVisibleSteps = Int(ceil(length / (2 * tickSpacing))) + 2
        let origin = scale.boundedRange?.lowerBound ?? 0
        let centerIndex = scale.coordinate(of: currentValue) ?? (currentValue - origin) / stepSize
        let baseTick = centerIndex.rounded()
        guard baseTick.isFinite else { return }
        let sign = axis == .horizontal ? ValueScrubbingMath.directionalSign(axis: axis, layoutDirection: layoutDirection) : -1
        let lineWidth = max(pixelLength, 1)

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

        for offset in (-halfVisibleSteps)...halfVisibleSteps {
            let tickIndex = baseTick + Double(offset)
            let candidate = scale.step == nil ? origin.addingProduct(tickIndex, stepSize) : scale.tick(at: tickIndex)
            guard let tickValue = candidate, tickValue.isFinite else { continue }
            if let bounds = scale.boundedRange, !bounds.contains(tickValue) {
                continue
            }
            let deltaSteps = (tickValue - currentValue) / stepSize
            let tickPosition = centerCoord + CGFloat(deltaSteps * sign) * tickSpacing
            let snapped = VerticalTextMetrics.snappedToPixel(tickPosition, pixelLength: pixelLength)
            guard snapped >= 0, snapped <= length else { continue }

            let isMajor = tickIndex.truncatingRemainder(dividingBy: Double(majorTickStride)) == 0
            let isNeutral = scale.neutralDetent.map { detent in abs(tickValue - detent.value) <= stepSize * 0.25 } ?? false
            let tickStyle: (heightRatio: CGFloat, color: Color, widthMultiplier: CGFloat) =
                switch (isNeutral, isMajor) {
                    case (true, _): (0.65, palette[.accent].swiftUIColor, 1.5)
                    case (false, true): (0.52, palette[.secondary].swiftUIColor, 1.0)
                    case (false, false): (0.30, palette[.muted].swiftUIColor, 1.0)
                }
            let tickHeight = breadth * tickStyle.heightRatio
            let startBreadth = breadth - tickHeight - 4
            let tickPath = segment(along: snapped, from: startBreadth, to: breadth - 4)
            context.stroke(tickPath, with: .color(tickStyle.color), lineWidth: lineWidth * tickStyle.widthMultiplier)
        }

        let needlePos = VerticalTextMetrics.snappedToPixel(centerCoord, pixelLength: pixelLength)
        let needle = segment(along: needlePos, from: 2, to: breadth - 2)
        context.stroke(needle, with: .color(palette[.accent].swiftUIColor), lineWidth: max(2, lineWidth * 2))
    }
}
