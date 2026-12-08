import CoreGraphics
import Darwin
import Foundation
import SwiftUI
import simd

// --- [MODELS] --------------------------------------------------------------------------

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        let folded = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        let mixed = (folded ^ (folded >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

private struct StarfieldFlight {
    private var distance = 0.0
    private var surge = 0.0
    private var leg: (start: ContinuousClock.Instant, surging: Bool)?

    mutating func retarget(_ target: Bool?, at instant: ContinuousClock.Instant) {
        (distance, surge) = frame(at: instant)
        leg = target.map { (instant, $0) }
    }

    func frame(at instant: ContinuousClock.Instant) -> (distance: Double, surge: Double) {
        guard let leg else { return (distance, surge) }
        let elapsed = leg.start.duration(to: instant) / .seconds(1)
        let (target, rate) = leg.surging ? (1.0, 5.0) : (0.0, 2.2)
        let change = (surge - target) * expm1(-rate * elapsed)
        let accelerationDistance = target * elapsed - change / rate
        let travel = distance + 0.035 * elapsed + (0.55 - 0.035) * accelerationDistance
        return (travel.truncatingRemainder(dividingBy: 1), surge + change)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct Starfield: ViewModifier {
    // --- [CLEARANCE]

    struct Clearances: PreferenceKey {
        static var defaultValue: [Anchor<CGRect>] { [] }

        static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
            value.append(contentsOf: nextValue())
        }
    }

    private static let clearanceFeather: CGFloat = 8
    private static let clearanceHorizontalPadding: CGFloat = 12
    private static let clearanceCornerRadius: CGFloat = 16

    private static func clearancePath(in bounds: CGRect) -> Path? {
        guard !bounds.isEmpty else { return nil }
        let clearing = bounds.insetBy(dx: -clearanceHorizontalPadding, dy: -clearanceFeather)
        return RoundedRectangle(cornerRadius: clearanceCornerRadius, style: .continuous).path(in: clearing)
    }

    // --- [PLAYBACK]

    let isSurging: Bool
    @Environment(\.motionPreference) private var motion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var flight = StarfieldFlight()
    @State private var pointer: CGPoint?
    @State private var visible = false
    @State private var scrolling = false

    init(isSurging: Bool) {
        self.isSurging = isSurging
    }

    func body(content: Content) -> some View {
        let playing = visible && !scrolling && scenePhase == .active && appearsActive && motion == .system
        let tracksPointer = playing && isEnabled && !suppressesPointerHover
        let target = playing ? (tracksPointer && isSurging) : nil
        let aim = tracksPointer ? pointer : nil
        let palette = theme.colors
        let dim = colorScheme == .dark ? palette[.disabled] : palette.accent.opacity(0.35)
        let soft = colorScheme == .dark ? palette.secondary : palette.accent.opacity(0.55)
        let colors = [dim, dim, soft, palette.accent] + Self.distribution.accentHues

        content
            .backgroundPreferenceValue(Clearances.self) { anchors in
                GeometryReader { geometry in
                    let clearances = anchors.compactMap { anchor in Self.clearancePath(in: geometry[anchor]) }
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !playing)) { _ in
                        let frame = flight.frame(at: .now)
                        Canvas { context, size in
                            if !clearances.isEmpty {
                                context.clipToLayer(options: .inverse) { mask in
                                    mask.addFilter(.blur(radius: Self.clearanceFeather))
                                    for path in clearances {
                                        mask.fill(path, with: .color(.white))
                                    }
                                }
                            }
                            Self.draw(in: &context, size: size, colors: colors, aim: aim, distance: frame.distance, surge: playing ? frame.surge : 0)
                        }
                    }
                }
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transaction { transaction in transaction.animation = nil }
            }
            .transformPreference(Clearances.self) { anchors in anchors.removeAll() }
            .onGeometryChange(for: Bool.self) { geometry in
                EffectViewport(geometry).hasVisibleArea
            } action: { isVisible in
                visible = isVisible
            }
            .onScrollPhaseChange { _, phase in scrolling = phase.isScrolling }
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                    case .active(let location): pointer = location
                    case .ended: pointer = nil
                }
            }
            .onChange(of: target) { _, next in flight.retarget(next, at: .now) }
            .onAppear { flight.retarget(target, at: .now) }
            .onDisappear {
                flight.retarget(nil, at: .now)
                pointer = nil
                scrolling = false
            }
    }

    // --- [PROJECTION]

    private static let distribution = {
        let accentHues: [Color] = [.teal, .pink, .blue]
        let accents = 3..<(4 + accentHues.count)
        let seed = Bundle.main.bundleIdentifier?.unicodeScalars.reduce(UInt64(1_469_598_103_934_665_603)) { hash, scalar in
            (hash ^ UInt64(scalar.value)) &* 1_099_511_628_211
        }
        var random = SplitMix64(state: seed ?? 0x6C75_6D65_6E00_0001)
        let stars: [(direction: SIMD2<Double>, phase: Double, color: Int)] = (0..<240).map { index in
            let x = Double.random(in: -1...1, using: &random)
            let y = Double.random(in: -1...1, using: &random)
            let phase = Double.random(in: 0..<1, using: &random)
            let color = index.isMultiple(of: 11) ? Int.random(in: accents, using: &random) : index % 3
            return (SIMD2(x, y), phase, color)
        }
        return (stars: stars, accentHues: accentHues)
    }()

    private static func draw(in context: inout GraphicsContext, size: CGSize, colors: [Color], aim: CGPoint?, distance: Double, surge: Double) {
        guard size.width > 0, size.height > 0 else { return }
        let viewport = CGRect(origin: .zero, size: size)
        let middle = SIMD2(Double(size.width), Double(size.height)) / 2
        let origin =
            if let aim, viewport.contains(aim) {
                middle + (SIMD2(Double(aim.x), Double(aim.y)) - middle) * 0.2
            } else {
                middle
            }
        let reach = max(Double(size.width), Double(size.height)) * 0.55
        let bounds = viewport.insetBy(dx: -20, dy: -20)
        let streakScale = surge > 0.02 ? 1 + 0.6 * surge : nil

        for star in Self.distribution.stars {
            let phase = star.phase - distance
            let depth = max(0.02, phase > 0 ? phase : phase + 1)
            let ray = star.direction * (reach * 0.12)
            let projected = origin + ray / depth
            let head = CGPoint(x: projected.x, y: projected.y)
            let tail = streakScale.map { scale -> CGPoint in
                let point = origin + ray / min(1, depth * scale)
                return CGPoint(x: point.x, y: point.y)
            }
            guard bounds.contains(head) || tail.map(bounds.contains) == true else { continue }

            let nearness = 1 - depth
            let calm = min(1, max(0, (simd_distance(projected, middle) / reach - 0.12) / 0.33))
            let radius = 0.35 + 1.1 * nearness
            let ink = GraphicsContext.Shading.color(colors[star.color])
            context.opacity = (0.12 + 0.6 * nearness * nearness) * (0.25 + 0.75 * calm * calm)

            if let tail {
                var trail = Path()
                trail.move(to: tail)
                trail.addLine(to: head)
                context.stroke(trail, with: ink, style: StrokeStyle(lineWidth: radius * 0.9, lineCap: .round))
            } else {
                let spot = CGRect(x: projected.x - radius, y: projected.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: spot), with: ink)
            }
        }
    }
}
