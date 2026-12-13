public import Foundation
public import SwiftUI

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
    private let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @FocusState private var isFocused: Bool
    @State private var lastHapticMark: Double?

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale, axis: Axis = .horizontal, majorTickStride: Int = 5, tickSpacing: CGFloat? = nil,
        format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...2)), onEditingChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.title = title
        _value = value
        self.scale = scale
        self.axis = axis
        self.majorTickStride = max(1, majorTickStride)
        requestedSpacing = tickSpacing.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.format = format
        self.onEditingChanged = onEditingChanged
    }

    private var tickSpacing: CGFloat { max(pixelLength, requestedSpacing ?? theme.spacing.sm + theme.spacing.xxs) }

    // --- [BODY]

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let clamped = scale.clamp(value)
        let readout = Text(verbatim: scale.formatted(clamped, as: format))
        let horizontal = axis == .horizontal
        let breadth = theme.spacing.xl + 2 * theme.spacing.sm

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
                        get: { value },
                        set: { updated, transaction in
                            $value.transaction(transaction).wrappedValue = updated
                            let mark = closestMark(to: scale.clamp(value))
                            switch lastHapticMark {
                            case let previous? where previous != mark:
                                lastHapticMark = mark
                                _ = HapticGate.shared.trigger(.alignment, policy: motionPolicy)
                            default: break
                            }
                        }), scale: scale, axis: axis, pointsPerStep: tickSpacing,
                    onEditingChanged: { editing in
                        lastHapticMark = editing ? closestMark(to: scale.clamp(value)) : nil
                        onEditingChanged?(editing)
                    })
        }
    }

    // --- [RENDERING]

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
        let padding = theme.spacing.xs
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

        func drawMark(at value: Double, depth: CGFloat, role: Palette.Role, width: CGFloat = 1) {
            let along = snapToPixel(centerCoord + CGFloat((value - currentValue) / increment * sign) * tickSpacing)
            switch along {
            case 0...length:
                let tickPath = segment(along: along, from: max(padding, end - depth), to: end)
                context.stroke(tickPath, with: .color(palette[isEnabled ? role : .disabled].swiftUIColor), lineWidth: width * pixelLength)
            default: break
            }
        }

        let offsets = length > 0 && breadth > 0 && baseTick.isFinite ? -halfVisibleSteps...halfVisibleSteps : nil
        offsets.map { offsets in
            offsets.forEach { offset in
                let index = baseTick + Double(offset)
                let candidate = scale.step == nil ? origin.addingProduct(index, increment) : scale.tick(at: index)
                let major = index.truncatingRemainder(dividingBy: Double(majorTickStride)) == 0
                candidate.flatMap { tick in tick != scale.neutralDetent?.value && (scale.boundedRange?.contains(tick) ?? tick.isFinite) ? tick : nil }.map { tick in
                    drawMark(at: tick, depth: breadth / (major ? 2 : 4), role: major ? .secondary : .muted)
                }
            }
        }
        scale.neutralDetent.map { drawMark(at: $0.value, depth: breadth, role: .accent, width: 2) }
        let needlePos = snapToPixel(centerCoord)
        let needle = segment(along: needlePos, from: padding / 2, to: breadth - padding / 2)
        context.stroke(needle, with: .color(palette[isEnabled ? .accent : .disabled].swiftUIColor), lineWidth: 2 * pixelLength)
    }
}
