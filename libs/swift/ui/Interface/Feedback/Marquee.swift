internal import Clocks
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

    var body: some View {
        HStack(spacing: gap ?? 0) {
            content
            gap.map { _ in content }
        }.lineLimit(1).fixedSize().offset(x: -travelled * distance)
    }
}

struct MarqueeLaps: Equatable {
    struct Run: Hashable {
        let distance: CGFloat
        let travelTime: Duration
        let pause: Duration
        let returns: Bool

        var lap: Duration { (pause + travelTime) * (returns ? 2 : 1) }
    }

    private var finished: Run?

    func current(_ run: Run?) -> Run? { run == finished ? nil : run }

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
        let gap = travel == .wrap ? marquee.gap ?? spacing.xxl : nil
        let distance = gap.map { contentWidth + $0 } ?? overflow
        let mayMove = isEnabled && motionPolicy.permitsMotion && !renderActivity.isPaused && !isVoiceOverEnabled
        let isCutOff = containerWidth > 0 && overflow > pixelLength
        let run =
            isTriggered && mayMove && isCutOff && marquee.speed > 0
            ? MarqueeLaps.Run(distance: distance, travelTime: .seconds(distance / marquee.speed), pause: marquee.pause, returns: travel == .bounce) : nil
        let current = laps.current(run)
        let fade = min(marquee.maximumFadeFraction, (marquee.fadeWidth ?? spacing.md) / max(containerWidth, 1))

        let fades = marquee.overflow == .fade && isCutOff
        let resting = content.lineLimit(1).truncationMode(.tail).opacity(current == nil && !fades ? 1 : 0).frame(minWidth: 0, maxWidth: .infinity, alignment: alignment)

        resting.overlay(alignment: .leading) {
            fades && current == nil
                ? content.lineLimit(1).fixedSize().frame(width: containerWidth, alignment: .leading).mask {
                    LinearGradient(stops: [.init(color: .black, location: 1 - fade), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
                }.accessibilityHidden(true).allowsHitTesting(false) : nil
        }.overlay(alignment: .leading) {
            current.map { run in
                PhaseAnimator([0.0, 1.0]) { travelled in
                    MarqueeRow(content: content, gap: gap, distance: run.distance, travelled: travelled)
                } animation: { phase in
                    phase == 1 || run.returns ? .linear(duration: run.travelTime / .seconds(1)).delay(run.pause / .seconds(1)) : nil
                }.id(run).frame(width: containerWidth, alignment: .leading).mask {
                    LinearGradient(
                        stops: [.init(color: .clear, location: 0), .init(color: .black, location: fade), .init(color: .black, location: 1 - fade), .init(color: .clear, location: 1)],
                        startPoint: .leading, endPoint: .trailing)
                }.accessibilityHidden(true).allowsHitTesting(false)
            }
        }.background { content.lineLimit(1).fixedSize().hidden().onGeometryChange(for: CGFloat.self, of: \.size.width) { width in contentWidth = width } }.onGeometryChange(
            for: CGFloat.self, of: \.size.width
        ) { width in containerWidth = width }.onRestFilteredHover(suppress: !isEnabled) { isHovered = $0 != .ended }.onChange(of: isHovered || trigger == .active(true)) { _, isWanted in
            laps.ask(isWanted)
        }.task(id: current) {
            switch (current, marquee.repeats) {
            case (let run?, let repeats?):
                switch await Result(catching: { () async throws(any Error) in try await clock.sleep(for: run.lap * repeats) }) {
                case .success: laps.finish(run)
                case .failure: ()
                }
            case (nil, _), (_, nil): ()
            }
        }.help(isCutOff ? help ?? Text(verbatim: "") : Text(verbatim: "")).accessibilityRepresentation { content }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marquee(_ trigger: Marquee.Trigger = .automatic, travel: Marquee.Travel = .wrap, help: Text? = nil) -> some View {
        modifier(MarqueeModifier(trigger: trigger, travel: travel, help: help))
    }
}
