internal import Clocks
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Marquee: Hashable, Sendable {
    public enum Trigger: Hashable, Sendable {
        case automatic
        case hover
        case active(Bool)
    }

    public enum Travel: Hashable, Sendable {
        case wrap
        case bounce
    }

    public enum Overflow: Hashable, Sendable {
        case truncate
        case fade
    }

    public var speed: CGFloat = 32
    public var pause: Duration = .seconds(1.5)
    public var repeats: Int? = 1
    public var gap: CGFloat? = nil
    public var fadeWidth: CGFloat? = nil
    public var maximumFadeFraction: CGFloat = 0.5
    public var overflow: Overflow = .truncate
}

struct MarqueeRow<Content: View>: View {
    let content: Content
    let gap: CGFloat?
    let distance: CGFloat
    let travelled: Double
    var isWhole = true
    var measured: (CGFloat) -> Void = { _ in }

    var body: some View {
        HStack(spacing: gap ?? 0) {
            content.reportsIdealWidth(measured)
            gap.map { _ in content.allowsHitTesting(false).accessibilityHidden(true).focusable(false) }
        }.lineLimit(1).fixedSize(horizontal: isWhole, vertical: true).offset(x: -travelled * distance)
    }
}

struct MarqueeLaps: Equatable {
    struct Run: Hashable {
        let distance: CGFloat
        let travelTime: Duration
        let pause: Duration
        let returns: Bool
        let repeats: Int?

        var duration: Duration? {
            repeats.flatMap { count in
                let seconds = (pause / .seconds(1) + travelTime / .seconds(1)) * (returns ? 2 : 1) * Double(count)
                return count > 0 ? Duration(secondCount: seconds) : nil
            }
        }
    }

    private var finished: Run?

    func current(_ run: Run?) -> Run? { run.flatMap { $0 == finished || $0.travelTime <= .zero || $0.repeats != nil && $0.duration == nil ? nil : $0 } }

    mutating func finish(_ run: Run) { finished = run }

    mutating func ask(_ isWanted: Bool) { finished = isWanted ? nil : finished }
}

private struct MarqueeModifier: ViewModifier {
    @Environment(\.theme.marquee) private var marquee
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.continuousClock) private var clock
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.multilineTextAlignment) private var textAlignment
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled

    @State private var containerWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var isHovered = false
    @State private var laps = MarqueeLaps()

    let trigger: Marquee.Trigger
    let travel: Marquee.Travel
    let help: Text?

    private var isTriggered: Bool {
        switch trigger {
        case .automatic: true
        case .hover: isHovered
        case .active(let isActive): isActive
        }
    }

    private var alignment: Alignment {
        switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    func body(content: Content) -> some View {
        let overflow = contentWidth - containerWidth
        let isCutOff = containerWidth > 0 && overflow > pixelLength
        let gap = travel == .wrap ? marquee.gap?.nonnegativeFinite ?? spacing.xxl : nil
        let distance = gap.map { contentWidth + $0 } ?? overflow
        let mayMove = isEnabled && motionPolicy.permitsMotion && !renderActivity.isPaused && !isVoiceOverEnabled && (marquee.repeats ?? 1) > 0
        let travelTime = isTriggered && mayMove && isCutOff ? marquee.speed.positiveFinite.flatMap { Duration(secondCount: Double(distance / $0)) } : nil
        let current = laps.current(travelTime.map { MarqueeLaps.Run(distance: distance, travelTime: $0, pause: max(.zero, marquee.pause), returns: travel == .bounce, repeats: marquee.repeats) })
        let fades = marquee.overflow == .fade && isCutOff
        let fade = min(0.5, marquee.maximumFadeFraction.nonnegativeFinite ?? 0, (marquee.fadeWidth?.nonnegativeFinite ?? spacing.md) / max(containerWidth, pixelLength))
        let (pause, seconds) = ((current?.pause ?? .zero) / .seconds(1), (current?.travelTime ?? .zero) / .seconds(1))
        let legs = [(0.0, pause), (1.0, seconds)] + (travel == .bounce ? [(1.0, pause), (0.0, seconds)] : [])

        let row = KeyframeAnimator(initialValue: 0.0, repeating: current != nil) { travelled in
            MarqueeRow(content: content, gap: current == nil ? nil : gap, distance: current?.distance ?? 0, travelled: current == nil ? 0 : travelled, isWhole: current != nil || fades) { width in
                contentWidth = width
            }
        } keyframes: { _ in
            KeyframeTrack { KeyframeTrackContentBuilder<Double>.buildArray(legs.map { place, duration in LinearKeyframe(place, duration: duration) }) }
        }.id(current).truncationMode(.tail).frame(minWidth: 0, maxWidth: .infinity, alignment: current == nil && !fades ? alignment : .leading).mask {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(current == nil ? 1 : 0), location: 0), .init(color: .black, location: fade), .init(color: .black, location: 1 - fade),
                    .init(color: .black.opacity(current == nil && !fades ? 1 : 0), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
        }.onGeometryChange(for: CGFloat.self, of: \.size.width) { width in containerWidth = width }.onHoverIntent { hovered in
            isHovered = hovered
            laps.ask(hovered && (trigger == .automatic || trigger == .hover))
        }.onChange(of: trigger) { laps.ask(isTriggered) }.task(id: current) {
            switch (current, current?.duration) {
            case (let run?, let duration?) where (try? await clock.sleep(for: duration)) != nil && !Task.isCancelled: laps.finish(run)
            case (_, _): ()
            }
        }
        switch help {
        case let help? where isCutOff: row.help(help)
        default: row
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marquee(_ trigger: Marquee.Trigger = .automatic, travel: Marquee.Travel = .wrap, help: Text? = nil) -> some View {
        modifier(MarqueeModifier(trigger: trigger, travel: travel, help: help))
    }
}
