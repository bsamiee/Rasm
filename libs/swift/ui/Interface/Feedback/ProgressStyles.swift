internal import Algorithms
public import Appearance
internal import Errors
public import Foundation
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MeterSegment<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let value: Double
    public let tint: AdaptiveColor

    public init(id: ID, title: LocalizedStringResource, value: Double, tint: AdaptiveColor) {
        self.id = id
        self.title = title
        self.value = value.nonnegative
        self.tint = tint
    }
}

public struct MeterReading: Equatable, Sendable {
    public let values: [Double]
    public let capacity: Double?
    public let total: Double

    public init(values: [Double], capacity: Double? = nil) {
        self.values = values.map(\.nonnegative)
        self.capacity = capacity.flatMap { limit in limit.isFinite && limit >= 0 ? limit : nil }
        total = self.values.reduce(0, +)
    }

    public var isOverCapacity: Bool { capacity.map { limit in total > limit } ?? false }

    public var fill: Double {
        switch capacity {
        case 0: 0
        case let limit?: min(1, total / limit)
        case nil: total > 0 ? 1 : 0
        }
    }

    public func pixelBoundaries(totalPixels: CGFloat) -> [CGFloat] {
        let filled = (totalPixels.nonnegative.rounded(.down) * fill).rounded()
        return values.reductions(+).map { running in (filled * (running / max(total, .leastNonzeroMagnitude))).rounded() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint {
    fileprivate var nonnegative: Self { isFinite ? max(0, self) : 0 }

    fileprivate var positive: Self? { isFinite && self > 0 ? self : nil }
}

extension ProgressViewStyleConfiguration { fileprivate var fraction: Double? { fractionCompleted.flatMap { fraction in fraction.isFinite ? fraction.clamped(to: 0...1) : nil } } }

extension ProgressViewStyle {
    public static func meter(thickness: CGFloat? = nil, tone: Palette.Role = .accent, thresholds: KeyValuePairs<Palette.Role, Double> = [:]) -> Self where Self == MeterProgressViewStyle {
        Self(thickness: thickness?.positive, tone: tone, thresholds: thresholds)
    }

    public static func segmented<ID>(_ segments: [MeterSegment<ID>], capacity: Double? = nil, showsLegend: Bool = true) -> Self where Self == SegmentedProgressViewStyle<ID> {
        Self(segments: segments, capacity: capacity, showsLegend: showsLegend)
    }

    public static func ring(diameter: CGFloat? = nil, lineWidth: CGFloat? = nil, tone: Palette.Role = .accent) -> Self where Self == RingProgressViewStyle {
        Self(diameter: diameter?.positive ?? 28, lineWidth: lineWidth?.positive ?? 3, tone: tone)
    }

    public static func inlineTask(onCancel: (@MainActor () -> Void)? = nil) -> Self where Self == InlineTaskProgressViewStyle { Self(onCancel: onCancel) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MeterProgressViewStyle: ProgressViewStyle {
    let thickness: CGFloat?
    let tone: Palette.Role
    let thresholds: KeyValuePairs<Palette.Role, Double>

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.pixelLength) private var pixelLength

    public static func metrics(for controlSize: ControlSize) -> (role: Typography.Role, thickness: CGFloat) {
        switch controlSize {
        case .mini: (.caption, 4)
        case .small: (.caption, 5)
        case .large, .extraLarge: (.body, 8)
        case .regular, _: (.subheadline, 6)
        }
    }

    public func makeBody(configuration: Configuration) -> some View {
        let metrics = Self.metrics(for: controlSize)
        let fraction = configuration.fraction
        let height = max(pixelLength, VerticalTextMetrics.snappedToPixel(thickness ?? metrics.thickness, pixelLength: pixelLength))
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            ProgressLabels(configuration: configuration, axis: .horizontal, role: metrics.role)
            MeterTrack { width in
                switch fraction {
                case let fraction?:
                    let reached = thresholds.filter { _, threshold in fraction >= threshold }.max { lhs, rhs in lhs.value < rhs.value }
                    Rectangle().fill(theme.colors[reached?.key ?? tone]).frame(width: VerticalTextMetrics.snappedToPixel(width * fraction, pixelLength: pixelLength))
                case nil: AmbientCycle(period: 1.5, rest: 0.5) { phase in Capsule().fill(theme.colors[tone]).frame(width: width / 3).padding(.leading, width * (4 * phase - 1) / 3) }
                }
            }.frame(idealWidth: theme.spacing.xxl * 4).frame(height: height).motionAnimation(theme.motion.animation(for: .snappy), value: fraction)
        }.firstTextMidlineGuide(role: metrics.role)
    }
}

public struct SegmentedProgressViewStyle<ID: Hashable & Sendable>: ProgressViewStyle {
    let segments: [MeterSegment<ID>]
    let capacity: Double?
    let showsLegend: Bool

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo: .caption) private var barThickness = 8.0

    public func makeBody(configuration: Configuration) -> some View {
        let reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            ProgressLabels(configuration: configuration, axis: .horizontal, role: .subheadline, valueTone: reading.isOverCapacity ? .warning : .secondary)
            MeterTrack { width in
                let ends = reading.pixelBoundaries(totalPixels: width / pixelLength)
                HStack(spacing: 0) {
                    ForEach(Array(zip(segments, zip([0] + ends, ends))), id: \.0.id) { segment, span in
                        Rectangle().fill(segment.tint).frame(width: (span.1 - span.0) * pixelLength).overlay(alignment: .leading) {
                            Rectangle().fill(theme.colors[.disabledSurface]).frame(width: differentiateWithoutColor && span.0 > 0 && span.1 > span.0 ? pixelLength : 0)
                        }
                    }
                }
            }.frame(height: barThickness)
            showsLegend || differentiateWithoutColor
                ? FlowLayout(spacing: theme.spacing.md, lineSpacing: theme.spacing.xs) {
                    ForEach(segments) { segment in
                        HStack(spacing: theme.spacing.xs) {
                            Circle().fill(segment.tint).frame(width: barThickness, height: barThickness).accessibilityHidden(true)
                            Text(segment.title).foregroundStyle(theme.colors.primary)
                            Text(segment.value, format: .number).monospacedDigit().foregroundStyle(theme.colors.secondary)
                        }.font(theme.typography.caption).accessibilityElement(children: .combine)
                    }
                } : nil
        }
    }
}

public struct RingProgressViewStyle: ProgressViewStyle {
    let diameter: CGFloat
    let lineWidth: CGFloat
    let tone: Palette.Role

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: theme.spacing.sm) {
            ProgressRing(fraction: configuration.fraction, diameter: diameter, lineWidth: min(diameter / 2, lineWidth), tone: tone)
            ProgressLabels(configuration: configuration, axis: .vertical, role: .subheadline)
        }
    }
}

public struct InlineTaskProgressViewStyle: ProgressViewStyle {
    let onCancel: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.fontResolutionContext) private var fontResolutionContext

    public func makeBody(configuration: Configuration) -> some View {
        let firstRole: Typography.Role = configuration.label == nil && configuration.currentValueLabel != nil ? .caption : .callout
        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            ProgressRing(fraction: configuration.fraction, diameter: max(12, theme.typography.opticalCapHeight(for: firstRole, in: fontResolutionContext) + 4), lineWidth: 2, tone: .accent)
            ProgressLabels(configuration: configuration, axis: .vertical, role: .callout).firstTextMidlineGuide(role: firstRole)
            Spacer(minLength: theme.spacing.sm)
            onCancel.map { cancel in
                Button(LocalizedStringResource("Cancel", bundle: .module), systemImage: "xmark", action: cancel).labelStyle(.iconOnly).font(theme.typography.caption).buttonStyle(.borderless).help(
                    Text("Cancel", bundle: .module))
            }
        }
    }
}

private struct ProgressLabels: View {
    let configuration: ProgressViewStyleConfiguration
    let axis: Axis
    let role: Typography.Role
    var valueTone = Palette.Role.secondary

    @Environment(\.theme) private var theme

    var body: some View {
        let label = configuration.label?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.primary)
        let valueFont = theme.typography.font(for: axis == .horizontal ? role : .caption)
        let value = configuration.currentValueLabel?.font(valueFont).monospacedDigit().foregroundStyle(theme.colors[valueTone]).contentTransition(.opacity)
        switch (configuration.label, configuration.currentValueLabel, axis) {
        case (nil, nil, _): EmptyView()
        case (_, _, .horizontal):
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                label
                Spacer(minLength: theme.spacing.sm)
                value
            }
        case (_, _, .vertical):
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                label
                value
            }
        }
    }
}

private struct MeterTrack<Fill: View>: View {
    @ContentBuilder let fill: (CGFloat) -> Fill

    @Environment(\.theme) private var theme

    var body: some View { GeometryReader { geometry in fill(geometry.size.width).frame(maxWidth: .infinity, alignment: .leading) }.background(theme.colors[.disabledSurface]).clipShape(Capsule()) }
}

private struct ProgressRing: View {
    let fraction: Double?
    let diameter: CGFloat
    let lineWidth: CGFloat
    let tone: Palette.Role

    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            Circle().strokeBorder(theme.colors[.disabledSurface], lineWidth: lineWidth)
            switch fraction {
            case let fraction?: arc(length: fraction, turn: 0).motionAnimation(theme.motion.animation(for: .snappy), value: fraction)
            case nil: AmbientCycle(period: 1.2, rest: 0) { phase in arc(length: 0.28, turn: phase) }
            }
        }.frame(width: diameter, height: diameter)
    }

    private func arc(length: Double, turn: Double) -> some View {
        Circle().inset(by: lineWidth / 2).trim(from: 0, to: length).stroke(theme.colors[tone], style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)).rotationEffect(.degrees(360 * turn - 90))
    }
}

private struct AmbientCycle<Content: View>: View {
    let period: TimeInterval
    let rest: Double
    @ContentBuilder let content: (Double) -> Content

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity

    var body: some View {
        let paused = renderActivity.isPaused || !motionPolicy.permitsAmbientMotion
        TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: paused)) { context in
            content(paused ? rest : (context.date.timeIntervalSinceReferenceDate / period).truncatingRemainder(dividingBy: 1))
        }
    }
}
