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
        destructiveThreshold: Double? = nil,
    ) -> Self {
        Self(thickness: thickness, tone: tone, warningThreshold: warningThreshold, destructiveThreshold: destructiveThreshold)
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
    private let destructiveThreshold: Double?

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        thickness: CGFloat? = nil,
        tone: Palette.Role = .accent,
        warningThreshold: Double? = nil,
        destructiveThreshold: Double? = nil,
    ) {
        explicitThickness = thickness.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.tone = tone
        self.warningThreshold = warningThreshold.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.destructiveThreshold = destructiveThreshold.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fraction = configuration.fractionCompleted.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        let barHeight = max(pixelLength, VerticalTextMetrics.snappedToPixel(resolvedThickness, pixelLength: pixelLength))
        let role = Self.headerRole(for: controlSize)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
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
                            .foregroundStyle(theme.colors.secondary)
                            .contentTransition(.opacity)
                    }
                }
                .font(theme.typography.font(for: role))
            }

            meterTrack(fraction: fraction)
                .frame(idealWidth: theme.spacing.xxl * 4)
                .frame(height: barHeight)
                .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: fraction)
        }
        .firstTextMidlineGuide(role: role)
    }

    public static func headerRole(for controlSize: ControlSize) -> Typography.Role {
        switch controlSize {
            case .mini, .small: .caption
            case .regular: .subheadline
            case .large, .extraLarge: .body
            @unknown default: .subheadline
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

    private func meterTrack(fraction: Double?) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            if let fraction {
                let role: Palette.Role =
                    switch (destructiveThreshold, warningThreshold) {
                        case (let threshold?, _) where fraction >= threshold: .destructive
                        case (_, let threshold?) where fraction >= threshold: .warning
                        default: tone
                    }
                let filled = min(width, max(0, VerticalTextMetrics.snappedToPixel(width * fraction, pixelLength: pixelLength)))
                Rectangle()
                    .fill(theme.colors[role])
                    .frame(width: filled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let paused = renderActivity.isPaused || !motionPolicy.permitsAmbientMotion
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: paused)) { context in
                    let segmentWidth = width / 3
                    let phase = paused ? 0.5 : (context.date.timeIntervalSinceReferenceDate / 1.5).truncatingRemainder(dividingBy: 1)
                    let offset = (width + segmentWidth) * phase - segmentWidth
                    Capsule()
                        .fill(theme.colors[tone])
                        .frame(width: segmentWidth)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .offset(x: layoutDirection == .rightToLeft ? -offset : offset)
                }
            }
        }
        .background(theme.colors[.disabledSurface])
        .clipShape(Capsule())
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

            Canvas { context, size in
                let totalPixels = (size.width * displayScale).rounded(.down)
                let boundaries = reading.pixelBoundaries(totalPixels: totalPixels)
                for (tint, (leading, trailing)) in zip(resolvedTints, zip([CGFloat.zero] + boundaries, boundaries)) where trailing > leading {
                    let start = layoutDirection == .rightToLeft ? totalPixels - trailing : leading
                    let rect = CGRect(x: start / displayScale, y: 0, width: (trailing - leading) / displayScale, height: size.height)
                    context.fill(Path(rect), with: .color(tint))
                }
                if differentiateWithoutColor, let last = boundaries.last {
                    let divider = theme.colors[.disabledSurface].color(for: colorScheme, contrast: contrast).swiftUIColor
                    for boundary in Set(boundaries) where boundary > 0 && boundary < last {
                        let x = layoutDirection == .rightToLeft ? totalPixels - boundary - 1 : boundary
                        context.fill(Path(CGRect(x: x / displayScale, y: 0, width: 1 / displayScale, height: size.height)), with: .color(divider))
                    }
                }
            }
            .background(theme.colors[.disabledSurface])
            .clipShape(Capsule())
            .frame(height: barThickness)
            .accessibilityHidden(showsLegend || differentiateWithoutColor)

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
        self.lineWidth = min(self.diameter * 0.5, lineWidth.isFinite && lineWidth > 0 ? lineWidth : 3)
        self.tone = tone
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fraction = configuration.fractionCompleted.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }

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

    private func ringGraphic(fraction: Double?) -> some View {
        ZStack {
            Circle()
                .strokeBorder(theme.colors[.disabledSurface], lineWidth: lineWidth)
            if let fraction {
                Circle()
                    .inset(by: lineWidth * 0.5)
                    .trim(from: 0, to: fraction)
                    .stroke(theme.colors[tone], style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: fraction)
            } else {
                let paused = renderActivity.isPaused || !motionPolicy.permitsAmbientMotion
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: paused)) { context in
                    let angle = paused ? 0 : (context.date.timeIntervalSinceReferenceDate * 300).truncatingRemainder(dividingBy: 360)
                    Circle()
                        .inset(by: lineWidth * 0.5)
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
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public init(onCancel: (@MainActor () -> Void)? = nil) {
        self.onCancel = onCancel
    }

    public func makeBody(configuration: Configuration) -> some View {
        let role: Typography.Role = configuration.label == nil && configuration.currentValueLabel != nil ? .caption : .callout
        let capHeight = theme.typography.opticalCapHeight(for: role, in: fontResolutionContext)
        let indicatorDiameter = max(12, capHeight + 4)

        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            ProgressView(value: configuration.fractionCompleted)
                .progressViewStyle(.ring(diameter: indicatorDiameter, lineWidth: 2))
                .labelsHidden()
            if configuration.label != nil || configuration.currentValueLabel != nil {
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    if let label = configuration.label {
                        label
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
                .firstTextMidlineGuide(role: role)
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
