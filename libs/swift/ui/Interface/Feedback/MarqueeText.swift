public import Foundation
internal import Motion
public import SwiftUI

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
    @State private var anchorDate = Date.distantPast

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
        let animates = overflows && motionPolicy.permitsAmbientMotion && !renderActivity.isPaused
        let cycleDistance = contentWidth + gap
        let travelDuration = cycleDistance > 0 ? TimeInterval(cycleDistance / speed) : 0
        let totalCycle = pauseDuration + travelDuration

        Group {
            if animates, totalCycle > 0 {
                TimelineView(.animation(paused: false)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(anchorDate)).truncatingRemainder(dividingBy: totalCycle)
                    let travel = max(0, elapsed - pauseDuration)
                    let rawOffset = CGFloat(travel) * speed
                    let signedOffset = layoutDirection == .rightToLeft ? rawOffset : -rawOffset
                    HStack(spacing: gap) {
                        singleLineText
                        singleLineText
                            .accessibilityHidden(true)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: signedOffset)
                }
            } else {
                singleLineText
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            singleLineText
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
        .onAppear {
            anchorDate = Date()
        }
        .onChange(of: overflows) { _, isOverflowing in
            if isOverflowing { anchorDate = Date() }
        }
    }

    private var singleLineText: some View {
        text.lineLimit(1)
    }
}
