internal import Appearance
public import Foundation
public import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RulerOrientation: Hashable, CaseIterable, Sendable {
    case horizontal
    case vertical

    public var axis: Axis {
        switch self {
            case .horizontal: .horizontal
            case .vertical: .vertical
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RulerDial: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    @Binding private var value: Double
    private let scale: NumericScale
    private let orientation: RulerOrientation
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
    @State private var lastHapticTickIndex: Int?

    public init(
        _ title: LocalizedStringResource,
        value: Binding<Double>,
        scale: NumericScale,
        orientation: RulerOrientation = .horizontal,
        majorTickStride: Int = 5,
        tickSpacing: CGFloat = 10,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)),
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil,
    ) {
        self.title = title
        _value = value
        self.scale = scale
        self.orientation = orientation
        self.majorTickStride = max(2, majorTickStride)
        self.tickSpacing = tickSpacing.isFinite ? max(4, tickSpacing) : 10
        self.format = format
        self.onEditingChanged = onEditingChanged
    }

    private var stepSize: Double {
        scale.step ?? (scale.span.map { span in span / 100 } ?? 1)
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
                drawTicks(in: &context, size: size, currentValue: clamped, palette: resolved)
            }
            .frame(
                minWidth: orientation == .horizontal ? 120 : 40,
                idealHeight: orientation == .horizontal ? 38 : 140,
                maxHeight: orientation == .horizontal ? 38 : .infinity,
            )
            .surface(.control(), in: shape)
            .valueScrubbing(
                $value,
                scale: scale,
                axis: orientation.axis,
                pointsPerStep: tickSpacing,
                onEditingChanged: onEditingChanged,
            )
            .focusable(isEnabled)
            .onChange(of: clamped) { _, updated in
                let tickIndex = Int((updated / stepSize).rounded())
                if lastHapticTickIndex != tickIndex {
                    lastHapticTickIndex = tickIndex
                    _ = HapticGate.shared.trigger(.alignment, policy: motionPolicy)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(clamped, format: format))
    }

    // --- [RENDERING]

    private func drawTicks(
        in context: inout GraphicsContext,
        size: CGSize,
        currentValue: Double,
        palette: ResolvedPalette,
    ) {
        let length = orientation == .horizontal ? size.width : size.height
        let breadth = orientation == .horizontal ? size.height : size.width
        guard length > 0, breadth > 0, stepSize > 0 else { return }

        let centerCoord = length * 0.5
        let halfVisibleSteps = Int(ceil(length / (2 * tickSpacing))) + 2
        let centerIndex = currentValue / stepSize
        let baseTick = Int(centerIndex.rounded())
        let lineWidth = max(pixelLength, 1)

        func segment(along position: CGFloat, from start: CGFloat, to end: CGFloat) -> Path {
            var path = Path()
            switch orientation {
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
            let tickIndex = baseTick + offset
            let tickValue = Double(tickIndex) * stepSize
            if let bounds = scale.boundedRange, !bounds.contains(tickValue) {
                continue
            }
            let deltaSteps = Double(tickIndex) - centerIndex
            let rawPosition = centerCoord + CGFloat(deltaSteps) * tickSpacing
            let snapped = VerticalTextMetrics.snappedToPixel(rawPosition, pixelLength: pixelLength)
            guard snapped >= 0, snapped <= length else { continue }

            let isMajor = tickIndex.isMultiple(of: majorTickStride)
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
