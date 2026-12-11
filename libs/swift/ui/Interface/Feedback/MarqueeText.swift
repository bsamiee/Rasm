public import Foundation
internal import Motion
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Text {
    @MainActor
    public func marquee(
        speed: CGFloat = 32,
        gap: CGFloat = 32,
        pauseDuration: TimeInterval = 1.5,
        fadeWidth: CGFloat = 12,
    ) -> some View {
        MarqueeText(self, speed: speed, gap: gap, pauseDuration: pauseDuration, fadeWidth: fadeWidth)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarqueeText: View {
    private let text: Text
    private let speed: CGFloat
    private let gap: CGFloat
    private let pauseDuration: TimeInterval
    private let fadeWidth: CGFloat

    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var containerWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var anchorDate: Date?

    public init(
        _ text: Text,
        speed: CGFloat = 32,
        gap: CGFloat = 32,
        pauseDuration: TimeInterval = 1.5,
        fadeWidth: CGFloat = 12,
    ) {
        self.text = text
        self.speed = speed.isFinite && speed > 0 ? speed : 32
        self.gap = gap.isFinite && gap >= 0 ? gap : 32
        self.pauseDuration = pauseDuration.isFinite && pauseDuration >= 0 ? pauseDuration : 1.5
        self.fadeWidth = fadeWidth.isFinite && fadeWidth >= 0 ? fadeWidth : 12
    }

    public init(
        _ key: LocalizedStringResource,
        speed: CGFloat = 32,
        gap: CGFloat = 32,
        pauseDuration: TimeInterval = 1.5,
        fadeWidth: CGFloat = 12,
    ) {
        self.init(Text(key), speed: speed, gap: gap, pauseDuration: pauseDuration, fadeWidth: fadeWidth)
    }

    public init(
        verbatim: String,
        speed: CGFloat = 32,
        gap: CGFloat = 32,
        pauseDuration: TimeInterval = 1.5,
        fadeWidth: CGFloat = 12,
    ) {
        self.init(Text(verbatim: verbatim), speed: speed, gap: gap, pauseDuration: pauseDuration, fadeWidth: fadeWidth)
    }

    public var body: some View {
        let overflows = contentWidth > containerWidth + 1 && containerWidth > 0
        let cycleDistance = contentWidth + gap
        let travelDuration = cycleDistance > 0 ? TimeInterval(cycleDistance / speed) : 0
        let totalCycle = pauseDuration + travelDuration
        let animates = overflows && totalCycle.isFinite && totalCycle > 0 && motionPolicy.permitsAmbientMotion && !renderActivity.isPaused

        text.lineLimit(1)
            .truncationMode(.tail)
            .opacity(animates ? 0 : 1)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                if animates {
                    TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(anchorDate ?? context.date)).truncatingRemainder(dividingBy: totalCycle)
                        let distance = CGFloat(max(0, elapsed - pauseDuration)) * speed
                        HStack(spacing: gap) {
                            text.lineLimit(1)
                            text.lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: layoutDirection == .rightToLeft ? distance : -distance)
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            .mask {
                if animates, fadeWidth > 0, containerWidth > fadeWidth * 2 {
                    let stop = min(0.25, Double(fadeWidth / containerWidth))
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: stop),
                            .init(color: .black, location: 1 - stop),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing,
                    )
                } else {
                    Rectangle()
                }
            }
            .background {
                text.lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                        if width.isFinite { contentWidth = width }
                    }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                if width.isFinite { containerWidth = width }
            }
            .onChange(of: animates, initial: true) { _, running in
                anchorDate = running ? Date() : nil
            }
            .onChange(of: totalCycle) { _, _ in
                if animates { anchorDate = Date() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }
}
