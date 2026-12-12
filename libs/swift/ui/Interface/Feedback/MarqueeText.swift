internal import Foundation
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

extension Text {
    @MainActor public func marquee(speed: CGFloat = 32, gap: CGFloat = 32, pause: Duration = .seconds(1.5), fadeWidth: CGFloat = 12) -> some View {
        MarqueeText(
            text: self, speed: speed.isFinite && speed > 0 ? speed : 32, gap: gap.isFinite && gap >= 0 ? gap : 32, pause: max(.zero, pause) / .seconds(1),
            fadeWidth: fadeWidth.isFinite && fadeWidth >= 0 ? fadeWidth : 12)
    }
}

private struct MarqueeText: View {
    let text: Text
    let speed: CGFloat
    let gap: CGFloat
    let pause: TimeInterval
    let fadeWidth: CGFloat

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var containerWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var start = Date.now

    var body: some View {
        let scrolls = containerWidth > 0 && contentWidth > containerWidth + 1 && motionPolicy.permitsAmbientMotion && !renderActivity.isPaused
        let cycle: TimeInterval? = scrolls ? pause + TimeInterval((contentWidth + gap) / speed) : nil
        let fades = scrolls && fadeWidth > 0 && containerWidth > fadeWidth * 2
        let (edge, inset): (SwiftUI.Color, CGFloat) = fades ? (.clear, min(0.25, fadeWidth / containerWidth)) : (.black, 0)
        let velocity = layoutDirection == .rightToLeft ? speed : -speed

        text.lineLimit(1).truncationMode(.tail).opacity(scrolls ? 0 : 1).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).overlay(alignment: .leading) {
            cycle.map { cycle in
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(start)).truncatingRemainder(dividingBy: cycle)
                    HStack(spacing: gap) {
                        text
                        text
                    }.lineLimit(1).fixedSize().offset(x: CGFloat(max(0, elapsed - pause)) * velocity)
                }.accessibilityHidden(true).allowsHitTesting(false)
            }
        }.mask {
            LinearGradient(
                stops: [.init(color: edge, location: 0), .init(color: .black, location: inset), .init(color: .black, location: 1 - inset), .init(color: edge, location: 1)], startPoint: .leading,
                endPoint: .trailing)
        }.background { text.lineLimit(1).fixedSize().hidden().onGeometryChange(for: CGFloat.self, of: \.size.width) { contentWidth = $0 } }.onGeometryChange(for: CGFloat.self, of: \.size.width) {
            width in containerWidth = width
        }.onChange(of: cycle) { start = .now }.accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}
