private import CasePathsCore
public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RulerDialMetrics: Hashable, Sendable {
    public var feedback: AdjustmentFeedback = .stops
    public var showsHeader: Bool = true
    public var surface: SurfaceStyle.Tier? = .control()
    public var corners: CornerRadii.Tier = .control
    public var spacing: CGFloat? = nil
    public var breadth: CGFloat? = nil
    public var padding: CGFloat? = nil
    public var tickSpacing: CGFloat = 10
    public var majorEvery: Int = 5
    public var majorDepth: CGFloat = 0.5
    public var minorDepth: CGFloat = 0.25
    public var tickWidth: CGFloat = 1
    public var neutralWidth: CGFloat = 2
    public var needleWidth: CGFloat = 2
    public var needleInset: CGFloat = 0.5
    public var centerEmphasis: CGFloat = 0
    public var edgeOpacity: Double = 1
    public var majorColor: SolvedColorScheme.Role = .secondary
    public var minorColor: SolvedColorScheme.Role = .muted
    public var neutralColor: SolvedColorScheme.Role = .accent
    public var needleColor: SolvedColorScheme.Role = .accent
}

public struct RulerDial: View {
    @Edited private var values: SIMD2<Double>

    private let part: AdjustableAxis
    private let tickColor: ((Double) -> PerceptualColor?)?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double>, scale: NumericScale, limits: ClosedRange<Double>? = nil, axis: Axis = .horizontal,
        format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil, tickColor: ((Double) -> PerceptualColor?)? = nil
    ) { (_values, part, self.tickColor) = (Edited(value).part(\.paired), AdjustableAxis(title, on: scale, limits: limits, format: format, unit: unit).along(axis), tickColor) }

    public var body: some View {
        let metrics = theme.rulerDial
        let (layout, shape) = (part.axis.dimensions, theme.surfaceShape(metrics.corners))
        let breadth = metrics.breadth ?? theme.spacing.xl + 2 * theme.spacing.sm
        let spacing = max(pixelLength, metrics.tickSpacing.positiveFinite ?? pixelLength)
        let pointer = AdjustmentPointer.steps(every: spacing, movesScale: true)
        VStack(alignment: .leading, spacing: metrics.spacing ?? theme.spacing.xs) {
            metrics.showsHeader
                ? HStack(spacing: theme.spacing.xs) {
                    part.title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? .primary : .disabled))
                    Spacer(minLength: theme.spacing.xs)
                    part.describe(values.x, locale).font(theme.typography.code).monospacedDigit().foregroundStyle(.theme(.primary))
                }.accessibilityHidden(true) : nil

            Canvas { context, size in draw(in: context, size: size, spacing: spacing) }.mask {
                let edge = Color.black.opacity(metrics.edgeOpacity)
                LinearGradient(colors: [edge, .black, edge], startPoint: layout.startPoint, endPoint: layout.endPoint)
            }.frame(along: part.axis, minLength: breadth, maxLength: .infinity, breadth: breadth).surface(metrics.surface, in: shape).contentShape(.focusEffect, shape).modifier(
                Adjusting(session: $values, parts: [part], pointer: pointer, feedback: metrics.feedback)
            ).modifier(AdjustingElement(session: $values, parts: [part], pointer: pointer))
        }
    }

    private func draw(in context: GraphicsContext, size: CGSize, spacing: CGFloat) {
        let (metrics, scale) = (theme.rulerDial, part.admitted)
        let (length, breadth) = part.axis.oriented(size.width, size.height)
        let padding = min(breadth / 2, metrics.padding?.nonnegativeFinite ?? theme.spacing.xs)
        let direction: CGFloat = part.axis == .horizontal && layoutDirection == .leftToRight ? 1 : -1
        let current = scale.coordinate(of: values.x)

        func bar(_ distance: CGFloat, from start: CGFloat, to end: CGFloat, width: CGFloat) -> CGRect {
            let center: CGFloat = length / 2 + distance * spacing * direction
            let widthInPoints = width * pixelLength
            let along = (center - widthInPoints / 2).rounded(toPixel: pixelLength)
            let (x, y) = part.axis.oriented(along, start)
            let (width, height) = part.axis.oriented(widthInPoints, end - start)
            return CGRect(x: x, y: y, width: width, height: height)
        }

        func fill(_ bars: [CGRect], with role: SolvedColorScheme.Role) { context.fill(Path { $0.addRects(bars) }, with: .style(isEnabled ? role : .disabled)) }

        let ticks = scale.marks(around: values.x, along: length, every: spacing).compactMap { mark -> (role: SolvedColorScheme.Role, color: PerceptualColor?, bar: CGRect)? in
            let distance = CGFloat(mark.index - current)
            let isMajor = mark.index.truncatingRemainder(dividingBy: Double(max(metrics.majorEvery, 1))) == 0
            let (depth, role) = isMajor ? (breadth * metrics.majorDepth, metrics.majorColor) : (breadth * metrics.minorDepth, metrics.minorColor)
            let emphasized: CGFloat = depth + (breadth - depth) * metrics.centerEmphasis * exp(-2 * distance * distance)
            return (distance * spacing).isFinite
                ? (role, isEnabled ? tickColor?(mark.value) : nil, bar(distance, from: max(padding, breadth - padding - emphasized), to: breadth - padding, width: metrics.tickWidth)) : nil
        }
        Dictionary(grouping: ticks, by: \.role).forEach { role, group in
            fill(group.compactMap { $0.color == nil ? $0.bar : nil }, with: role)
            group.compactMap { tick in tick.color.map { (tick.bar, $0.swiftUIColor) } }.forEach { bar, color in context.fill(Path(bar), with: .color(color)) }
        }
        let neutral =
            scale.isEmpty
            ? nil
            : scale.neutral.map { CGFloat(scale.coordinate(of: $0) - current) }.flatMap { ($0 * spacing).isFinite ? bar($0, from: padding, to: breadth - padding, width: metrics.neutralWidth) : nil }
        let needle = bar(0, from: padding * metrics.needleInset, to: breadth - padding * metrics.needleInset, width: metrics.needleWidth)
        [(neutral, metrics.neutralColor), (needle, metrics.needleColor)].compactMap { rect, role in rect.map { ($0, role) } }.forEach { rect, role in fill([rect], with: role) }
    }
}
