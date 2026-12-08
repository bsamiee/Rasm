import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

struct MeterReading {
    // --- [READING]

    let values: [Double]
    let capacity: Double?
    let total: Double?
    let isOverCapacity: Bool
    let fill: Double

    private let cumulativeShares: [Double]

    init(values: [Double], capacity: Double?) {
        let values = values.map { value in value.isFinite ? max(0, value) : 0 }
        let scale = values.max() ?? 0
        let divisor = max(scale, .leastNonzeroMagnitude)
        var total = 0.0
        var weightTotal = 0.0
        var cumulativeShares = values.map { value in
            total += value
            weightTotal += value / divisor
            return weightTotal
        }
        if weightTotal > 0 {
            for index in cumulativeShares.indices { cumulativeShares[index] /= weightTotal }
        }
        let capacity = capacity.flatMap { value in value.isFinite && value >= 0 ? value.magnitude : nil }

        self.values = values
        self.capacity = capacity
        self.total = total.isFinite ? total : nil
        self.cumulativeShares = cumulativeShares
        self.isOverCapacity = capacity.map { total > $0 } ?? false
        self.fill =
            switch capacity {
                case .some(0): 0
                case .some(let limit): min(1, total / limit)
                case .none: total > 0 ? 1 : 0
            }
    }

    // --- [PARTITION]

    func partition(pixelCount: CGFloat) -> (width: CGFloat, boundaries: some Sequence<CGFloat>) {
        let pixels = pixelCount.isFinite ? max(0, pixelCount.rounded(.down)) : 0
        let filled = (pixels * fill).rounded()
        return (pixels, cumulativeShares.lazy.map { (filled * $0).rounded() })
    }
}

public struct SegmentedMeter: View {
    // --- [SEGMENTS]

    public struct Segment: Sendable {
        public let title: Text
        public let value: Double
        public let tint: Color

        public init(title: Text, value: Double, tint: Color) {
            self.title = title
            self.value = value
            self.tint = tint
        }
    }

    // --- [PRESENTATION]

    private let title: Text
    private let segments: [Segment]
    private let reading: MeterReading
    private let showsLegend: Bool
    private let format: @MainActor (Double) -> Text
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.interfaceTheme) private var theme
    @ScaledMetric(relativeTo: .caption) private var thickness = 8.0

    public init(
        _ title: Text,
        segments: [Segment],
        capacity: Double? = nil,
        showsLegend: Bool = true,
        format: @escaping @MainActor (Double) -> Text = { Text($0, format: .number) },
    ) {
        self.title = title
        self.segments = segments
        self.reading = MeterReading(values: segments.map(\.value), capacity: capacity)
        self.showsLegend = showsLegend
        self.format = format
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
            if reading.capacity != nil {
                summary.accessibilityRepresentation {
                    Gauge(value: reading.fill) {
                        title
                    } currentValueLabel: {
                        readout
                    }
                }
            } else {
                summary
            }
            if differentiateWithoutColor {
                VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) { entries }
                    .font(.caption)
            } else if showsLegend {
                bar.accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.metrics.itemSpacing) { entries }
                    VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) { entries }
                }
                .font(.caption)
            } else {
                bar.accessibilityRepresentation {
                    VStack { entries }
                }
            }
        }
    }

    private var summary: some View {
        LabeledContent {
            readout
        } label: {
            title
        }
    }

    private var readout: Text {
        if let total = reading.total, let capacity = reading.capacity {
            let used = format(total)
            let limit = format(capacity)
            return reading.isOverCapacity
                ? Text("\(used) of \(limit), over capacity", bundle: .module)
                : Text("\(used) of \(limit)", bundle: .module)
        }
        if let total = reading.total {
            return format(total)
        }
        return reading.isOverCapacity ? Text("Over capacity", bundle: .module) : Text("Total out of range", bundle: .module)
    }

    private var bar: some View {
        Canvas { context, size in
            let (width, boundaries) = reading.partition(pixelCount: size.width * displayScale)
            var leading = CGFloat.zero
            for (segment, trailing) in zip(segments, boundaries) {
                if trailing > leading {
                    let start = layoutDirection == .rightToLeft ? width - trailing : leading
                    let bounds = CGRect(x: start / displayScale, y: 0, width: (trailing - leading) / displayScale, height: size.height)
                    context.fill(Path(bounds), with: .color(segment.tint))
                }
                leading = trailing
            }
        }
        .background(.quaternary)
        .clipShape(.capsule)
        .frame(height: thickness)
    }

    private var entries: some View {
        ForEach(segments.indices, id: \.self) { index in
            let segment = segments[index]
            let formatted = format(reading.values[index])
            Group {
                if differentiateWithoutColor {
                    LabeledContent {
                        formatted
                    } label: {
                        segment.title
                    }
                } else {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(segment.tint)
                            .frame(width: thickness, height: thickness)
                            .accessibilityHidden(true)
                        segment.title
                        formatted
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(segment.title)
            .accessibilityValue(formatted)
        }
    }
}
