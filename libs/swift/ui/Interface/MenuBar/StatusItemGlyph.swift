internal import Algorithms
public import CasePaths
public import CoreGraphics
internal import Desktop
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StatusItemMetrics: Hashable, Sendable {
    public var size: CGSize = .init(width: 22, height: 18)
    public var artworkInset: CGFloat = 2
    public var haloWidth: CGFloat = 1
    public var statusDotDiameter: CGFloat = 5
    public var badgeDotDiameter: CGFloat = 6
    public var capsuleSize: CGSize = .init(width: 11, height: 9)
    public var capsuleFontSize: CGFloat = 7
    public var lineFontSize: CGFloat = 8.5
    public var sparklineInset: CGSize = .init(width: 1, height: 2)
    public var sparklineColumnFraction: CGFloat = 0.65
    public var sparklineMinimumColumnWidth: CGFloat = 2
    public var sparklineCornerRadius: CGFloat = 0.5
}

@CasePathable public enum StatusItemBadge: Hashable, Sendable {
    case dot
    case capsule(String)
    case symbol(String)
}

public struct StatusItemGlyph<Artwork: View>: View {
    private let badge: StatusItemBadge?
    private let hasStatusDot: Bool
    private let lines: [String]
    private let reading: (text: Text, axis: Axis)?
    private let sparkline: [Double]
    private let sparklineValue: Text?
    private let artwork: Artwork

    @Environment(\.configuredTheme.statusItem) private var metrics
    @Environment(\.displayScale) private var displayScale

    public init(
        badge: StatusItemBadge? = nil, hasStatusDot: Bool = false, lines: [String] = [], sparkline: [Double] = [], sparklineValue: Text? = nil, reading: Text? = nil, axis: Axis = .vertical,
        @ContentBuilder artwork: () -> Artwork = { EmptyView() }
    ) {
        self.badge = badge
        self.hasStatusDot = hasStatusDot
        self.lines = lines
        self.reading = reading.map { ($0, axis) }
        self.sparkline = sparkline
        self.sparklineValue = sparklineValue
        self.artwork = artwork()
    }

    public var body: some View {
        let size = metrics.size.isPositiveFinite ? metrics.size : StatusItemMetrics().size
        switch reading {
        case (let text, let axis)?:
            AnyLayout(along: axis, spacing: metrics.haloWidth) {
                glyph(in: size)
                text.font(readingFont).lineLimit(1).fixedSize()
            }
        case nil: glyph(in: size)
        }
    }

    private var readingFont: Font { .system(size: metrics.lineFontSize, weight: .semibold).monospacedDigit() }

    private func glyph(in size: CGSize) -> some View {
        ZStack {
            artwork.padding(metrics.artworkInset)
            switch sparkline.last {
            case let value?:
                StatusItemSparkline(values: sparkline, metrics: metrics, scale: displayScale).padding(.horizontal, metrics.sparklineInset.width).padding(.vertical, metrics.sparklineInset.height)
                    .accessibilityElement().accessibilityValue(sparklineValue ?? (value.isFinite ? Text(value, format: .percent.precision(.fractionLength(0))) : Text(.unavailable)))
            case nil: EmptyView()
            }
            VStack(spacing: 0) { ForEach(lines.enumerated(), id: \.offset) { _, line in Text(verbatim: line).font(readingFont).lineLimit(1).frame(maxHeight: .infinity) } }
        }.frame(width: size.width, height: size.height).overlay(alignment: .bottomTrailing) {
            hasStatusDot ? mark(size: CGSize(width: metrics.statusDotDiameter, height: metrics.statusDotDiameter)) : nil
            hasStatusDot ? nil : badge?[case: \.symbol].map(badgeImage)
        }.overlay(alignment: .topTrailing) {
            switch badge {
            case .dot: mark(size: CGSize(width: metrics.badgeDotDiameter, height: metrics.badgeDotDiameter))
            case .capsule(let text): mark(text, size: metrics.capsuleSize)
            case .symbol(let symbol): hasStatusDot ? badgeImage(symbol) : nil
            case nil: EmptyView()
            }
        }.compositingGroup().frame(minWidth: 0, idealWidth: size.width, maxWidth: size.width, minHeight: 0, idealHeight: size.height, maxHeight: size.height).visualEffect { effect, geometry in
            effect.scaleEffect(min(geometry.size.width / size.width, geometry.size.height / size.height))
        }.aspectRatio(size.width / size.height, contentMode: .fit)
    }

    private func badgeImage(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: metrics.lineFontSize, weight: .medium)).padding(metrics.haloWidth).background { Circle().blendMode(.destinationOut) }.accessibilityHidden(true)
    }

    private func mark(_ text: String? = nil, size: CGSize) -> some View {
        let halo = metrics.haloWidth
        return ZStack {
            text.map { text in Text(verbatim: text).font(.system(size: metrics.capsuleFontSize, weight: .bold).monospacedDigit()).lineLimit(1).padding(.horizontal, 2 * halo).blendMode(.destinationOut)
            }
        }.frame(minWidth: size.width).frame(height: size.height).background { Capsule() }.compositingGroup().padding(halo).background { Capsule().blendMode(.destinationOut) }
    }
}

struct StatusItemSparkline: Shape {
    let values: [Double]
    let metrics: StatusItemMetrics
    let scale: CGFloat

    func columns(in rect: CGRect) -> [CGRect] {
        let scale = scale.positiveFinite ?? 1
        let frame = rect.isFiniteNonEmpty ? rect.pixelAligned(scale: scale) : .zero
        let pixel = 1 / scale
        let capacity = (frame.width / max(metrics.sparklineMinimumColumnWidth.positiveFinite ?? 0, 2 * pixel)).rounded(.down)
        let shown = frame.isEmpty ? [] : values.suffix(Int(min(max(1, capacity), CGFloat(values.count))))
        let edges = (0...shown.count).lazy.map { index in (frame.minX + frame.width * CGFloat(index) / CGFloat(max(1, shown.count))).pixelAligned(scale: scale) }
        return zip(shown, edges.adjacentPairs()).map { value, slot in
            let room = slot.1 - slot.0
            let width = min(room, max(pixel, (room * metrics.sparklineColumnFraction).pixelAligned(scale: scale)))
            let height = min(frame.height, max(pixel, (frame.height * (value.isFinite ? min(max(value, 0), 1) : 0)).pixelAligned(scale: scale)))
            return CGRect(x: min((slot.0 + (room - width) / 2).pixelAligned(scale: scale), slot.1 - width), y: frame.maxY - height, width: width, height: height)
        }
    }

    func path(in rect: CGRect) -> Path {
        let corner = CGSize(width: metrics.sparklineCornerRadius, height: metrics.sparklineCornerRadius)
        return Path { path in columns(in: rect).forEach { column in path.addRoundedRect(in: column, cornerSize: corner) } }
    }
}
