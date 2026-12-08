import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct EffectViewport: Equatable, Sendable {
    let width: CGFloat
    let hasVisibleArea: Bool

    init(_ geometry: GeometryProxy) {
        let bounds = CGRect(origin: .zero, size: geometry.size)
        width = bounds.width
        let visibleBounds = geometry.bounds(of: .scrollView).map { bounds.intersection($0) } ?? bounds
        hasVisibleArea = !visibleBounds.isEmpty
    }
}

public struct MarqueeText: View {
    // --- [CONFIGURATION]

    public enum Behavior: Equatable, Sendable {
        case wrap
        case bounce
    }

    private static let activationDelay: Duration = .milliseconds(350)
    private let text: Text
    private let isActive: Bool?
    private let behavior: Behavior

    public init(_ text: Text, isActive: Bool? = nil, behavior: Behavior = .wrap) {
        self.text = text
        self.isActive = isActive
        self.behavior = behavior
    }

    // --- [PLAYBACK]

    private struct Playback: Equatable {
        let text: Text
        let distance: CGFloat
        let viewportWidth: CGFloat
        let layoutDirection: LayoutDirection
        let behavior: Behavior
    }

    @Environment(\.motionPreference) private var preference
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @State private var admittedHover = false
    @State private var textWidth: CGFloat = 0
    @State private var viewport: EffectViewport?
    @State private var readyPlayback: Playback?

    public var body: some View {
        let line = text.lineLimit(1)
        let fullLine = line.fixedSize(horizontal: true, vertical: false)
        let measuredLine = fullLine.onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            textWidth = width
        }
        let viewportWidth = viewport?.width ?? 0
        let overflow = textWidth - viewportWidth
        let overflows = viewportWidth > 0 && overflow > pixelLength
        let spacing: CGFloat = 24
        let playback: Playback? =
            if overflows, viewport?.hasVisibleArea == true, scenePhase == .active, preference == .system, isActive ?? admittedHover {
                Playback(
                    text: text,
                    distance: behavior == .wrap ? textWidth + spacing : overflow,
                    viewportWidth: viewportWidth,
                    layoutDirection: layoutDirection,
                    behavior: behavior,
                )
            } else {
                nil
            }
        let playing = playback != nil && playback == readyPlayback
        let track = HStack(alignment: .firstTextBaseline, spacing: spacing) {
            measuredLine
            if playing, behavior == .wrap {
                fullLine
            }
        }
        .fixedSize(horizontal: true, vertical: false)

        line
            .opacity(0)
            .overlay(alignment: .leading) {
                Group {
                    if let playback, playing {
                        let duration = Duration.seconds(playback.distance / 44)
                        let bounces = playback.behavior == .bounce
                        HorizontalSweep(
                            content: track,
                            from: 0,
                            to: -playback.distance,
                            duration: bounces ? max(duration, Self.activationDelay) : duration,
                            reversalDelay: bounces ? Self.activationDelay : nil,
                        )
                    } else {
                        track
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.identity)
            }
            .mask {
                if overflows, !playing || behavior == .wrap {
                    let fade = min(12 / viewportWidth, 0.25)
                    LinearGradient(
                        stops: [
                            .init(color: playing ? .clear : .black, location: 0),
                            .init(color: .black, location: fade),
                            .init(color: .black, location: 1 - fade),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing,
                    )
                } else {
                    Rectangle().fill(.black)
                }
            }
            .transaction(value: playing) { transaction in transaction.animation = nil }
            .onGeometryChange(for: EffectViewport.self) { geometry in
                EffectViewport(geometry)
            } action: { viewport in
                self.viewport = viewport
            }
            .accessibilityRepresentation { text }
            .contentShape(.rect)
            .onAdmittedHover { admittedHover = $0 }
            .onDisappear { readyPlayback = nil }
            .onChange(of: playback) { readyPlayback = nil }
            .task(id: playback) {
                guard let playback else { return }
                do {
                    try await Task.sleep(for: Self.activationDelay)
                    try Task.checkCancellation()
                    readyPlayback = playback
                } catch {
                    return
                }
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func shimmer(isActive: Bool, highlight: Color = .primary.opacity(0.2)) -> some View {
        modifier(Shimmer(isActive: isActive, highlight: highlight))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct Shimmer: ViewModifier {
    @Environment(\.motionPreference) private var preference
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewport: EffectViewport?
    let isActive: Bool
    let highlight: Color

    func body(content: Content) -> some View {
        let playbackWidth: CGFloat? =
            if isActive, scenePhase == .active, preference == .system, let viewport, viewport.hasVisibleArea {
                viewport.width
            } else {
                nil
            }
        content
            .overlay {
                if let playbackWidth {
                    let band = playbackWidth * 0.38
                    HorizontalSweep(
                        content: LinearGradient(colors: [.clear, highlight, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: band),
                        from: -band,
                        to: playbackWidth,
                        duration: .seconds(1.7),
                        reversalDelay: nil,
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(playbackWidth)
                    .id(layoutDirection)
                    .blendMode(.sourceAtop)
                    .transition(.identity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .modifier(_ConditionalCompositingGroupEffect(isEnabled: playbackWidth != nil))
            .onGeometryChange(for: EffectViewport.self) { geometry in
                EffectViewport(geometry)
            } action: { viewport in
                self.viewport = viewport
            }
    }
}

private struct HorizontalSweep<Content: View>: View {
    let content: Content
    let from: CGFloat
    let to: CGFloat
    let duration: Duration
    let reversalDelay: Duration?
    @State private var startedAt = ContinuousClock.now

    var body: some View {
        let travel = duration / .seconds(1)
        let keyframes = KeyframeTimeline(initialValue: from) {
            switch reversalDelay {
                case let delay?:
                    LinearKeyframe(to, duration: travel)
                    LinearKeyframe(to, duration: delay / .seconds(1))
                    LinearKeyframe(from, duration: travel)
                    LinearKeyframe(from, duration: delay / .seconds(1))
                case nil:
                    LinearKeyframe(to, duration: travel)
            }
        }
        TimelineView(.animation) { _ in
            let elapsed = startedAt.duration(to: .now) / .seconds(1)
            content.offset(x: keyframes.value(time: elapsed.truncatingRemainder(dividingBy: keyframes.duration)))
        }
        .transaction { transaction in transaction.animation = nil }
    }
}
