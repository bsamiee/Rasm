public import Appearance
public import Foundation
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MeterSegment: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: LocalizedStringResource
    public let value: Double
    public let tint: AdaptiveColor

    public init(
        id: String,
        title: LocalizedStringResource,
        value: Double,
        tint: AdaptiveColor,
    ) {
        self.id = id
        self.title = title
        self.value = value.isFinite ? max(0, value) : 0
        self.tint = tint
    }
}

public struct MeterReading: Equatable, Sendable {
    public let values: [Double]
    public let capacity: Double?
    public let total: Double?
    public let isOverCapacity: Bool
    public let fill: Double
    private let cumulativeShares: [Double]

    public init(values: [Double], capacity: Double? = nil) {
        let sanitized = values.map { value in value.isFinite ? max(0, value) : 0 }
        let scale = max(sanitized.max() ?? 0, .leastNonzeroMagnitude)
        let running = sanitized.reduce(into: (total: 0.0, weight: 0.0, shares: [Double]())) { state, value in
            state.total += value
            state.weight += value / scale
            state.shares.append(state.weight)
        }
        let normalizedShares = running.weight > 0 ? running.shares.map { share in share / running.weight } : running.shares
        let validCapacity = capacity.flatMap { value in value.isFinite && value >= 0 ? value : nil }

        self.values = sanitized
        self.capacity = validCapacity
        self.total = running.total.isFinite ? running.total : nil
        self.cumulativeShares = normalizedShares
        self.isOverCapacity = validCapacity.map { limit in running.total > limit } ?? false
        self.fill =
            switch validCapacity {
                case 0: 0
                case let limit?: min(1, running.total / limit)
                case nil: running.total > 0 ? 1 : 0
            }
    }

    public func pixelBoundaries(totalPixels: CGFloat) -> [CGFloat] {
        let pixels = totalPixels.isFinite ? max(0, totalPixels.rounded(.down)) : 0
        let filled = (pixels * fill).rounded()
        return cumulativeShares.map { share in (filled * share).rounded() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProgressViewStyle where Self == MeterProgressViewStyle {
    public static var meter: Self { Self() }

    public static func meter(
        thickness: CGFloat? = nil,
        tone: Palette.Role = .accent,
        warningThreshold: Double? = nil,
    ) -> Self {
        Self(thickness: thickness, tone: tone, warningThreshold: warningThreshold)
    }
}

extension ProgressViewStyle where Self == SegmentedProgressViewStyle {
    public static func segmented(
        segments: [MeterSegment],
        capacity: Double? = nil,
        showsLegend: Bool = true,
    ) -> Self {
        Self(segments: segments, capacity: capacity, showsLegend: showsLegend)
    }
}

extension ProgressViewStyle where Self == RingProgressViewStyle {
    public static var ring: Self { Self() }

    public static func ring(diameter: CGFloat = 28, lineWidth: CGFloat = 3, tone: Palette.Role = .accent) -> Self {
        Self(diameter: diameter, lineWidth: lineWidth, tone: tone)
    }
}

extension ProgressViewStyle where Self == InlineTaskProgressViewStyle {
    public static var inlineTask: Self { Self() }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self {
        Self(onCancel: onCancel)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MeterProgressViewStyle: ProgressViewStyle {
    private let explicitThickness: CGFloat?
    private let tone: Palette.Role
    private let warningThreshold: Double?

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public init(
        thickness: CGFloat? = nil,
        tone: Palette.Role = .accent,
        warningThreshold: Double? = nil,
    ) {
        explicitThickness = thickness.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.tone = tone
        self.warningThreshold = warningThreshold.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fraction = configuration.fractionCompleted.map { value in min(max(value, 0), 1) } ?? 0
        let barHeight = VerticalTextMetrics.snappedToPixel(resolvedThickness, pixelLength: pixelLength)
        let fillRole: Palette.Role =
            if let warningThreshold, fraction >= warningThreshold {
                fraction >= 0.95 ? .destructive : .warning
            } else {
                tone
            }
        let capHeight =
            font.map { current in VerticalTextMetrics.capHeight(of: current, in: fontResolutionContext) }
            ?? theme.typography.opticalCapHeight(for: .subheadline, in: fontResolutionContext)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            if configuration.label != nil || configuration.currentValueLabel != nil {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    if let label = configuration.label {
                        label
                            .firstTextMidlineGuide(capHeight: capHeight)
                            .foregroundStyle(theme.colors.primary)
                    }
                    Spacer(minLength: theme.spacing.sm)
                    if let currentValueLabel = configuration.currentValueLabel {
                        currentValueLabel
                            .monospacedDigit()
                            .foregroundStyle(theme.colors.secondary)
                            .contentTransition(.opacity)
                    }
                }
                .font(headerFont)
            }

            MeterTrackLayout(fraction: fraction, pixelLength: pixelLength) {
                Capsule()
                    .fill(theme.colors[.disabledSurface])
                Capsule()
                    .fill(theme.colors[fillRole])
            }
            .frame(height: barHeight)
            .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: fraction)
        }
    }

    private var resolvedThickness: CGFloat {
        switch (explicitThickness, controlSize) {
            case (let explicit?, _): explicit
            case (nil, .mini): 4
            case (nil, .small): 5
            case (nil, .regular): 6
            case (nil, .large), (nil, .extraLarge): 8
            case (nil, _): 6
        }
    }

    private var headerFont: Font {
        switch controlSize {
            case .mini, .small: theme.typography.caption
            case .regular: theme.typography.subheadline
            case .large, .extraLarge: theme.typography.body
            @unknown default: theme.typography.subheadline
        }
    }
}

private struct MeterTrackLayout: Layout {
    let fraction: Double
    let pixelLength: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.width.flatMap { value in value.isFinite ? max(0, value) : nil } ?? 120
        let height = proposal.height.flatMap { value in value.isFinite ? max(0, value) : nil } ?? 6
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        guard let track = subviews.first else { return }
        track.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        guard subviews.count > 1 else { return }
        let clamped = min(max(fraction, 0), 1)
        let rawWidth = bounds.width * clamped
        let snappedWidth = VerticalTextMetrics.snappedToPixel(rawWidth, pixelLength: pixelLength)
        let clampedWidth = min(bounds.width, max(0, snappedWidth))
        subviews[1].place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: clampedWidth, height: bounds.height),
        )
    }
}

public struct SegmentedProgressViewStyle: ProgressViewStyle {
    private let segments: [MeterSegment]
    private let reading: MeterReading
    private let showsLegend: Bool

    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo: .caption) private var barThickness = 8.0

    public init(
        segments: [MeterSegment],
        capacity: Double? = nil,
        showsLegend: Bool = true,
    ) {
        self.segments = segments
        self.reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        self.showsLegend = showsLegend
    }

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedTints = segments.map { segment in
            segment.tint.color(for: colorScheme, contrast: contrast).swiftUIColor
        }
        let pairs = Array(zip(segments, resolvedTints))

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            if configuration.label != nil || configuration.currentValueLabel != nil {
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                    if let label = configuration.label {
                        label
                            .foregroundStyle(theme.colors.primary)
                    }
                    Spacer(minLength: theme.spacing.sm)
                    if let currentValueLabel = configuration.currentValueLabel {
                        currentValueLabel
                            .monospacedDigit()
                            .foregroundStyle(reading.isOverCapacity ? theme.colors.warning : theme.colors.secondary)
                    }
                }
                .font(theme.typography.subheadline)
            }

            if !differentiateWithoutColor {
                Canvas { context, size in
                    let totalPixels = size.width * displayScale
                    let boundaries = reading.pixelBoundaries(totalPixels: totalPixels)
                    for ((_, tint), (leading, trailing)) in zip(pairs, zip([CGFloat.zero] + boundaries, boundaries)) where trailing > leading {
                        let start = layoutDirection == .rightToLeft ? totalPixels - trailing : leading
                        let rect = CGRect(
                            x: start / displayScale,
                            y: 0,
                            width: (trailing - leading) / displayScale,
                            height: size.height,
                        )
                        context.fill(Path(rect), with: .color(tint))
                    }
                }
                .background(theme.colors[.disabledSurface])
                .clipShape(Capsule())
                .frame(height: barThickness)
                .accessibilityHidden(showsLegend)
            }

            if showsLegend || differentiateWithoutColor {
                FlowLayout(spacing: theme.spacing.md, lineSpacing: theme.spacing.xs) {
                    ForEach(segments) { segment in
                        HStack(spacing: theme.spacing.xs) {
                            Circle()
                                .fill(segment.tint)
                                .frame(width: barThickness, height: barThickness)
                                .accessibilityHidden(true)
                            Text(segment.title)
                                .foregroundStyle(theme.colors.primary)
                            Text(segment.value, format: .number)
                                .monospacedDigit()
                                .foregroundStyle(theme.colors.secondary)
                        }
                        .font(theme.typography.caption)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

public struct RingProgressViewStyle: ProgressViewStyle {
    private let diameter: CGFloat
    private let lineWidth: CGFloat
    private let tone: Palette.Role

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity

    public init(diameter: CGFloat = 28, lineWidth: CGFloat = 3, tone: Palette.Role = .accent) {
        self.diameter = diameter.isFinite && diameter > 0 ? diameter : 28
        self.lineWidth = lineWidth.isFinite && lineWidth > 0 ? lineWidth : 3
        self.tone = tone
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fraction = configuration.fractionCompleted.map { value in min(max(value, 0), 1) }

        HStack(spacing: theme.spacing.sm) {
            ringGraphic(fraction: fraction)
                .frame(width: diameter, height: diameter)
            if configuration.label != nil || configuration.currentValueLabel != nil {
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    if let label = configuration.label {
                        label
                            .font(theme.typography.subheadline)
                            .foregroundStyle(theme.colors.primary)
                    }
                    if let currentValueLabel = configuration.currentValueLabel {
                        currentValueLabel
                            .font(theme.typography.caption)
                            .monospacedDigit()
                            .foregroundStyle(theme.colors.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func ringGraphic(fraction: Double?) -> some View {
        if let fraction {
            ZStack {
                Circle()
                    .stroke(theme.colors[.disabledSurface], lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(theme.colors[tone], style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: fraction)
            }
        } else {
            let paused = renderActivity.isPaused || !motionPolicy.permitsAmbientMotion
            TimelineView(.animation(paused: paused)) { context in
                let angle = paused ? 0 : (context.date.timeIntervalSinceReferenceDate * 300).truncatingRemainder(dividingBy: 360)
                ZStack {
                    Circle()
                        .stroke(theme.colors[.disabledSurface], lineWidth: lineWidth)
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(theme.colors[tone], style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(angle - 90))
                }
            }
        }
    }
}

public struct InlineTaskProgressViewStyle: ProgressViewStyle {
    private let onCancel: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public init(onCancel: (@MainActor () -> Void)? = nil) {
        self.onCancel = onCancel
    }

    public func makeBody(configuration: Configuration) -> some View {
        let capHeight =
            font.map { current in VerticalTextMetrics.capHeight(of: current, in: fontResolutionContext) }
            ?? theme.typography.opticalCapHeight(for: .callout, in: fontResolutionContext)
        let indicatorDiameter = max(12, capHeight + 4)

        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            ProgressView(value: configuration.fractionCompleted)
                .progressViewStyle(.ring(diameter: indicatorDiameter, lineWidth: 2))
                .labelsHidden()
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                if let label = configuration.label {
                    label
                        .firstTextMidlineGuide(capHeight: capHeight)
                        .font(theme.typography.callout)
                        .foregroundStyle(theme.colors.primary)
                }
                if let currentValueLabel = configuration.currentValueLabel {
                    currentValueLabel
                        .font(theme.typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.colors.secondary)
                }
            }
            Spacer(minLength: theme.spacing.sm)
            if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(theme.typography.caption)
                        .accessibilityLabel(Text("Cancel", bundle: .module))
                }
                .buttonStyle(.borderless)
                .help(Text("Cancel", bundle: .module))
            }
        }
    }
}
