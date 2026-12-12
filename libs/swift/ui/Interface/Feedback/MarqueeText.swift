internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MarqueeTrigger: Hashable, Sendable {
    case automatic
    case hover
    case active(Bool)
}

public enum MarqueeTravel: Hashable, Sendable {
    case wrap(gap: CGFloat = 32)
    case bounce
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension Text {
    @MainActor public func marquee(speed: CGFloat = 32, pause: Duration = .seconds(1.5), fadeWidth: CGFloat = 12, trigger: MarqueeTrigger = .automatic, travel: MarqueeTravel = .wrap()) -> some View {
        MarqueeText(
            text: self, speed: speed.isFinite && speed > 0 ? speed : 32, pause: max(.zero, pause) / .seconds(1), fadeWidth: fadeWidth.isFinite && fadeWidth >= 0 ? fadeWidth : 12, trigger: trigger,
            travel: travel)
    }
}

private struct MarqueeText: View {
    let text: Text
    let speed: CGFloat
    let pause: TimeInterval
    let fadeWidth: CGFloat
    let trigger: MarqueeTrigger
    let travel: MarqueeTravel

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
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
        let activates =
            switch trigger {
            case .automatic: true
            case .hover: isHovered
            case .active(let active): active
            }
        let moves = activates && isEnabled && containerWidth > 0 && overflow > pixelLength && motionPolicy.permitsAmbientMotion && !renderActivity.isPaused && !isVoiceOverEnabled
        let gap: CGFloat? =
            switch travel {
            case .wrap(let gap): gap.isFinite ? max(0, gap) : 32
            case .bounce: nil
            }
        let travelTime = (gap.map { contentWidth + $0 } ?? overflow) / speed
        let duration = (pause + travelTime) * (gap == nil ? 2 : 1)
        let cycle = moves && duration.isFinite && duration > 0 ? duration : nil
        let inset = cycle.map { _ in min(0.5, fadeWidth / containerWidth) } ?? 0
        let edge: SwiftUI.Color = inset > 0 ? .clear : .black
        let direction: CGFloat = layoutDirection == .rightToLeft ? 1 : -1

        text.lineLimit(1).truncationMode(.tail).opacity(cycle == nil ? 1 : 0).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).overlay(alignment: .leading) {
            cycle.map { cycle in
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { _ in
                    let elapsed = (start.duration(to: .now) / .seconds(1)).truncatingRemainder(dividingBy: cycle)
                    let outbound = min(travelTime, max(0, elapsed - pause))
                    let inbound = gap == nil ? min(travelTime, max(0, elapsed - 2 * pause - travelTime)) : 0
                    HStack(spacing: gap ?? 0) {
                        text
                        gap.map { _ in text }
                    }.lineLimit(1).fixedSize().offset(x: CGFloat(outbound - inbound) * speed * direction)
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
