public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MarqueeTrigger: Hashable, Sendable {
    case automatic
    case hover
    case active(Bool)
}

public enum MarqueeTravel: Hashable, Sendable {
    case wrap(gap: CGFloat? = nil)
    case bounce
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MarqueeMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var speed: CGFloat
    public var pause: Duration
    public var fadeWidth: CGFloat?
    public var wrapGap: CGFloat?
    public var maximumFadeFraction: CGFloat

    public init(speed: CGFloat = 32, pause: Duration = .seconds(1.5), fadeWidth: CGFloat? = nil, wrapGap: CGFloat? = nil, maximumFadeFraction: CGFloat = 0.5) {
        self.speed = speed.isFinite && speed > 0 ? speed : 32
        self.pause = max(.zero, pause)
        self.fadeWidth = fadeWidth.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.wrapGap = wrapGap.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.maximumFadeFraction = maximumFadeFraction.isFinite && maximumFadeFraction >= 0 ? min(0.5, maximumFadeFraction) : 0.5
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var marqueeMetrics: MarqueeMetrics = .standard }

extension Text {
    @MainActor public func marquee(speed: CGFloat? = nil, pause: Duration? = nil, fadeWidth: CGFloat? = nil, trigger: MarqueeTrigger = .automatic, travel: MarqueeTravel = .wrap()) -> some View {
        MarqueeText(text: self, speed: speed, pause: pause, fadeWidth: fadeWidth, trigger: trigger, travel: travel)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MarqueeText: View {
    let text: Text
    let speed: CGFloat?
    let pause: Duration?
    let fadeWidth: CGFloat?
    let trigger: MarqueeTrigger
    let travel: MarqueeTravel

    @Environment(\.theme) private var theme
    @Environment(\.marqueeMetrics) private var metrics
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled

    @State private var containerWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var start = ContinuousClock.now
    @State private var isHovered = false

    var body: some View {
        let overflow = contentWidth - containerWidth
        let resolvedSpeed = speed.flatMap { value in value.isFinite && value > 0 ? value : nil } ?? metrics.speed
        let resolvedPause = max(.zero, pause ?? metrics.pause) / .seconds(1)
        let resolvedFadeWidth = fadeWidth.flatMap { value in value.isFinite && value >= 0 ? value : nil } ?? metrics.fadeWidth ?? theme.spacing.md
        let defaultGap = metrics.wrapGap ?? theme.spacing.xxl
        let activates =
            switch trigger {
            case .automatic: true
            case .hover: isHovered
            case .active(let active): active
            }
        let windowPaused = windowObserver.map { observer in !observer.isVisible || observer.isOccluded || observer.isMiniaturized } ?? false
        let moves = activates && isEnabled && containerWidth > 0 && overflow > pixelLength && motionPolicy.permitsAmbientMotion && !renderActivity.isPaused && !windowPaused && !isVoiceOverEnabled
        let gap: CGFloat? =
            switch travel {
            case .wrap(let gap): gap.flatMap { value in value.isFinite && value >= 0 ? value : nil } ?? defaultGap
            case .bounce: nil
            }
        let travelTime = (gap.map { contentWidth + $0 } ?? overflow) / resolvedSpeed
        let duration = (resolvedPause + travelTime) * (gap == nil ? 2 : 1)
        let cycle = moves && duration.isFinite && duration > 0 ? duration : nil
        let inset = cycle.map { _ in min(metrics.maximumFadeFraction, resolvedFadeWidth / containerWidth) } ?? 0
        let edge: SwiftUI.Color = inset > 0 ? .clear : .black
        let direction: CGFloat = layoutDirection == .rightToLeft ? 1 : -1

        text.lineLimit(1).truncationMode(.tail).opacity(cycle == nil ? 1 : 0).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).overlay(alignment: .leading) {
            cycle.map { cycle in
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { _ in
                    let elapsed = (start.duration(to: .now) / .seconds(1)).truncatingRemainder(dividingBy: cycle)
                    let outbound = min(travelTime, max(0, elapsed - resolvedPause))
                    let inbound = gap == nil ? min(travelTime, max(0, elapsed - 2 * resolvedPause - travelTime)) : 0
                    HStack(spacing: gap ?? 0) {
                        text
                        gap.map { _ in text }
                    }.lineLimit(1).fixedSize().offset(x: CGFloat(outbound - inbound) * resolvedSpeed * direction)
                }.accessibilityHidden(true).allowsHitTesting(false)
            }
        }.mask {
            LinearGradient(
                stops: [.init(color: edge, location: 0), .init(color: .black, location: inset), .init(color: .black, location: 1 - inset), .init(color: edge, location: 1)], startPoint: .leading,
                endPoint: .trailing)
        }.background { text.lineLimit(1).fixedSize().hidden().onGeometryChange(for: CGFloat.self, of: \.size.width) { contentWidth = $0 } }.onGeometryChange(for: CGFloat.self, of: \.size.width) {
            width in containerWidth = width
        }.onRestFilteredHover(suppress: trigger != .hover || !isEnabled) { isHovered = $0 != .ended }.onChange(of: cycle) { start = .now }.onChange(of: text) { start = .now }.onChange(
            of: layoutDirection
        ) { start = .now }.accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}
