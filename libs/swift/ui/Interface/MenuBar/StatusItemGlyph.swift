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
    public var pillSize: CGSize = .init(width: 11, height: 9)
    public var pillFontSize: CGFloat = 7
    public var lineFontSize: CGFloat = 8.5
    public var sparklineInset: CGSize = .init(width: 1, height: 2)
    public var sparklineColumnFraction: CGFloat = 0.65
    public var sparklineMinimumColumnWidth: CGFloat = 2
    public var sparklineCornerRadius: CGFloat = 0.5
}

public enum StatusItemBadge: Hashable, Sendable {
    case dot
    case pill(String)
}

public struct StatusItemGlyph<Artwork: View>: View {
    private let badge: StatusItemBadge?
    private let hasStatusDot: Bool
    private let lines: [String]
    private let sparkline: [Double]
    private let artwork: Artwork

    @Environment(\.theme.statusItem) private var metrics
    @Environment(\.displayScale) private var displayScale

    public init(badge: StatusItemBadge? = nil, hasStatusDot: Bool = false, lines: [String] = [], sparkline: [Double] = [], @ContentBuilder artwork: () -> Artwork = { EmptyView() }) {
        self.badge = badge
        self.hasStatusDot = hasStatusDot
        self.lines = lines
        self.sparkline = sparkline
        self.artwork = artwork()
    }

    public var body: some View {
        let size = metrics.size
        GeometryReader { geometry in
            let proportion = geometry.size.height / size.height
            ZStack {
                artwork.padding(metrics.artworkInset * proportion)
                StatusItemSparkline(values: sparkline, metrics: metrics, scale: displayScale).padding(.horizontal, metrics.sparklineInset.width * proportion).padding(
                    .vertical, metrics.sparklineInset.height * proportion)
                VStack(spacing: 0) {
                    ForEach(lines.enumerated(), id: \.offset) { _, line in
                        Text(verbatim: line).font(.system(size: metrics.lineFontSize * proportion, weight: .semibold).monospacedDigit()).lineLimit(1).frame(maxHeight: .infinity)
                    }
                }
            }.frame(width: geometry.size.width, height: geometry.size.height).overlay(alignment: .bottomTrailing) {
                hasStatusDot ? mark(size: CGSize(width: metrics.statusDotDiameter, height: metrics.statusDotDiameter), proportion: proportion) : nil
            }.overlay(alignment: .topTrailing) {
                switch badge {
                case .dot: mark(size: CGSize(width: metrics.badgeDotDiameter, height: metrics.badgeDotDiameter), proportion: proportion)
                case .pill(let text): mark(text, size: metrics.pillSize, proportion: proportion)
                case nil: EmptyView()
                }
            }.compositingGroup()
        }.frame(minWidth: 0, idealWidth: size.width, maxWidth: size.width, minHeight: 0, idealHeight: size.height, maxHeight: size.height).aspectRatio(size.width / size.height, contentMode: .fit)
    }

    private func mark(_ text: String? = nil, size: CGSize, proportion: CGFloat) -> some View {
        let halo = metrics.haloWidth * proportion
        return ZStack {
            text.map { text in
                Text(verbatim: text).font(.system(size: metrics.pillFontSize * proportion, weight: .bold).monospacedDigit()).lineLimit(1).padding(.horizontal, 2 * halo).blendMode(.destination_out)
            }
        }.frame(minWidth: size.width * proportion).frame(height: size.height * proportion).background { Capsule() }.compositingGroup().padding(halo).background {
            Capsule().blendMode(.destination_out)
        }
    }
}

struct StatusItemSparkline: Shape {
    let values: [Double]
    let metrics: StatusItemMetrics
    let scale: CGFloat

    func columns(in rect: CGRect) -> [CGRect] {
        let pixel = 1 / scale
        let minimumWidth = max(metrics.sparklineMinimumColumnWidth, 2 * pixel)
        let shown = values.suffix(max(1, Int(rect.width / minimumWidth)))
        let slot = rect.width / CGFloat(max(1, shown.count))
        let width = max(pixel, (slot * metrics.sparklineColumnFraction).pixelAligned(scale: scale))
        return shown.enumerated().map { index, value in
            let height = max(pixel, (rect.height * (value.isFinite ? min(max(value, 0), 1) : 0)).pixelAligned(scale: scale))
            return CGRect(x: (rect.minX + CGFloat(index) * slot + (slot - width) / 2).pixelAligned(scale: scale), y: rect.maxY - height, width: width, height: height)
        }
    }

    func path(in rect: CGRect) -> Path {
        let corner = CGSize(width: metrics.sparklineCornerRadius, height: metrics.sparklineCornerRadius)
        return Path { path in columns(in: rect).forEach { column in path.addRoundedRect(in: column, cornerSize: corner) } }
    }
}
