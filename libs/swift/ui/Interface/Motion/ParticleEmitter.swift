internal import Clocks
public import CoreGraphics
internal import DequeModule
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ParticleEmitter: Equatable, Sendable {
    public static let spray = Self()
    public static let rise = Self(count: 1, spread: .zero, distance: 50...60, sway: 20, turn: .degrees(10), scale: 1...1.2)

    public var count: Int = 11
    public var origin: UnitPoint = .center
    public var heading: Angle = .degrees(-90)
    public var spread: Angle = .degrees(45)
    public var distance: ClosedRange<CGFloat> = 40...90
    public var sway: CGFloat = 0
    public var swayCycles: Double = 0.7
    public var turn: Angle = .degrees(30)
    public var scale: ClosedRange<CGFloat> = 0.5...1.2
    public var flight: Spring = .smooth(duration: 1.15)
    public var restEpsilon: Double = 0.04
    public var limit: Int = 6

    func particles(of burst: Int) -> [Particle] { (0..<max(0, count)).map { index in Particle(index, of: burst, in: self) } }

    static func opacity(at progress: Double) -> Double { 1 - pow(2 * progress - 1, 4) }
}

struct Particle: Equatable, Sendable {
    private let travel: SIMD2<Double>
    private let sway: SIMD2<Double>
    private let phase: Double
    private let lean: Angle
    let scale: CGFloat

    fileprivate init(_ index: Int, of burst: Int, in emitter: ParticleEmitter) {
        let draw = Self.draw(UInt64(truncatingIfNeeded: burst &* emitter.count &+ index))
        let share: Double = emitter.count > 1 ? Double(index) / Double(emitter.count - 1) - 0.5 : 0
        let bearing = (emitter.heading + emitter.spread * share).radians
        let toward = SIMD2(cos(bearing), sin(bearing))
        travel = toward * Double(emitter.distance.lowerBound + (emitter.distance.upperBound - emitter.distance.lowerBound) * draw.x)
        sway = SIMD2(-toward.y, toward.x) * Double(emitter.sway) * (2 * draw.y - 1)
        phase = emitter.swayCycles * 2 * .pi
        lean = emitter.turn * (2 * draw.z - 1)
        scale = emitter.scale.lowerBound + (emitter.scale.upperBound - emitter.scale.lowerBound) * draw.w
    }

    func pose(at progress: Double) -> (offset: CGSize, turn: Angle, opacity: Double) {
        let offset = travel * progress + sway * (sin(phase * progress) * progress)
        return (CGSize(width: offset.x, height: offset.y), lean * progress, ParticleEmitter.opacity(at: progress))
    }

    private static func draw(_ number: UInt64) -> SIMD4<Double> {
        let seed = number &* 0x9E37_79B9_7F4A_7C15
        let first = (seed ^ (seed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        let second = (first ^ (first >> 27)) &* 0x94D0_49BB_1331_11EB
        let mixed = second ^ (second >> 31)
        let parts = SIMD4<UInt64>(mixed, mixed >> 16, mixed >> 32, mixed >> 48)
        return SIMD4<Double>(SIMD4<UInt16>(truncatingIfNeeded: parts)) / (Double(UInt16.max) + 1)
    }
}

struct Bursts: Equatable {
    struct Burst: Identifiable, Equatable {
        let id: Int
        let start: AnyClock<Duration>.Instant
        let deadline: AnyClock<Duration>.Instant
        let particles: [Particle]
    }

    private(set) var flying: Deque<Burst> = []
    private var count = 0

    var deadline: AnyClock<Duration>.Instant? { flying.lazy.map(\.deadline).min() }

    func launching(at now: AnyClock<Duration>.Instant, lasting lifetime: TimeInterval?, limit: Int, particles: (Int) -> [Particle]) -> Self {
        lifetime?.positiveFinite.flatMap { $0 < Double(Int64.max) ? $0 : nil }.map { span in
            var next = self
            next.count &+= 1
            next.flying.append(Burst(id: next.count, start: now, deadline: now.advanced(by: .seconds(span)), particles: particles(next.count)))
            next.keep(limit)
            return next
        } ?? self
    }

    mutating func keep(_ limit: Int) { flying.removeFirst(max(0, flying.count - max(1, limit))) }
    mutating func retire(at now: AnyClock<Duration>.Instant) { flying.removeAll { burst in burst.deadline <= now } }
}

private struct FlightFrame {
    let context: GraphicsContext
    let bounds: CGRect
    let symbols: [GraphicsContext.ResolvedSymbol]
    let travels: Bool
}

private struct ParticleEmitterModifier<Trigger: Equatable, Symbols: View>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.hasParticleEmitterLayer) private var hasLayer
    @Environment(\.continuousClock) private var sourceClock

    @State private var bursts = Bursts()
    @State private var clock: AnyClock<Duration>?

    private enum Placement { case layer, background, overlay }

    let trigger: Trigger
    let limit: Int
    let lifetime: TimeInterval
    let room: CGFloat
    let isBehind: Bool
    let fallback: Motion.Fallback
    var particles: (Int) -> [Particle] = { _ in [] }
    let symbols: Symbols
    let draw: (FlightFrame, Bursts.Burst, TimeInterval) -> Void

    private func render(at clock: AnyClock<Duration>) -> some View {
        let bursts = bursts.flying
        let travels = policy.permitsMotion
        return TimelineView(.animation(minimumInterval: activity.frameInterval, paused: activity.isPaused)) { _ in
            Canvas { context, size in
                let (now, bounds) = (clock.now, CGRect(origin: .zero, size: size).insetBy(dx: room, dy: room))
                let drawings = bursts.allSatisfy(\.particles.isEmpty) ? [] : context.symbols
                let frame = FlightFrame(context: context, bounds: bounds, symbols: drawings, travels: travels)
                bursts.forEach { burst in draw(frame, burst, burst.start.duration(to: now) / .seconds(1)) }
            } symbols: {
                symbols
            }
        }.padding(-room).allowsHitTesting(false).accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        let isShown = isEnabled && policy.limited(by: fallback).permitsCrossfade
        let flight = isShown && !bursts.flying.isEmpty ? clock.map(render) : nil
        let placement: Placement = hasLayer ? .layer : isBehind ? .background : .overlay
        content.overlay { placement == .overlay ? flight : nil }.background { placement == .background ? flight : nil }.background {
            placement == .layer ? flight.map { FlightReport(drawing: $0) } : nil
        }.onChange(of: trigger) {
            let time = clock ?? sourceClock.timeline
            clock = time
            bursts = bursts.launching(at: time.now, lasting: isShown && !activity.isPaused ? lifetime : nil, limit: limit, particles: particles)
        }.onChange(of: limit) { bursts.keep(limit) }.onChange(of: isShown) { bursts = isShown ? bursts : Bursts() }.onDisappear { (bursts, clock) = (Bursts(), nil) }.task(id: bursts.deadline) {
            do {
                switch (clock, bursts.deadline) {
                case (let clock?, let deadline?):
                    try await clock.sleep(until: deadline)
                    try Task.checkCancellation()
                    bursts.retire(at: clock.now)
                case (nil, _), (_, nil): return
                }
            } catch { return }
        }
    }
}

private struct FlightReport<Drawing: View>: View {
    @Environment(\.self) private var environment

    @Namespace private var id

    let drawing: Drawing

    var body: some View {
        Color.clear.anchorPreference(key: ReportedFlights.self, value: .bounds) { bounds in [ReportedFlight(id: id, bounds: bounds, drawing: drawing.environment(\.self, environment))] }
    }
}

private struct ReportedFlight: Identifiable {
    let id: Namespace.ID
    let bounds: Anchor<CGRect>
    let drawing: AnyView

    init(id: Namespace.ID, bounds: Anchor<CGRect>, drawing: some View) { (self.id, self.bounds, self.drawing) = (id, bounds, AnyView(drawing)) }
}

private struct ReportedFlights: PreferenceKey {
    static var defaultValue: [ReportedFlight] { [] }

    static func reduce(value: inout [ReportedFlight], nextValue: () -> [ReportedFlight]) { value += nextValue() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var hasParticleEmitterLayer = false }

extension GraphicsContext {
    fileprivate var symbols: [ResolvedSymbol] {
        Array(
            sequence(state: 0) { (index: inout Int) -> ResolvedSymbol? in
                defer { index += 1 }
                return resolveSymbol(id: index)
            })
    }
}

extension View {
    public func emit(_ emitter: ParticleEmitter = .spray, trigger: some Equatable, isBehind: Bool = false, fallback: Motion.Fallback = .fade, @ContentBuilder particles: () -> some View) -> some View {
        let reach = max(abs(emitter.distance.lowerBound), abs(emitter.distance.upperBound)) + abs(emitter.sway)
        return modifier(
            ParticleEmitterModifier(
                trigger: trigger, limit: emitter.limit, lifetime: emitter.flight.settlingDuration(target: 1.0, epsilon: emitter.restEpsilon.positiveFinite ?? .ulpOfOne),
                room: reach.nonnegativeFinite ?? 0, isBehind: isBehind, fallback: fallback, particles: emitter.particles(of:),
                symbols: Group(subviews: particles()) { views in ForEach(views.enumerated(), id: \.element.id) { index, view in view.tag(index) } }
            ) { frame, burst, age in
                let (bounds, symbols, travels) = (frame.bounds, frame.symbols, frame.travels)
                let toward: CGFloat = frame.context.environment.layoutDirection == .rightToLeft ? -1 : 1
                let start = CGPoint(x: bounds.midX + bounds.width * (emitter.origin.x - 0.5) * toward, y: bounds.minY + bounds.height * emitter.origin.y)
                let flown: Double = emitter.flight.value(target: 1.0, time: age)
                let progress = min(1, max(0, flown))
                let (count, time, movement): (Int, Double, CGFloat) = travels ? (burst.particles.count, progress, 1) : (1, 0.5, 0)
                let opacity = ParticleEmitter.opacity(at: progress)
                burst.particles.prefix(symbols.isEmpty ? 0 : count).enumerated().forEach { index, particle in
                    let pose = particle.pose(at: time)
                    let offset = CGSize(width: pose.offset.width * movement, height: pose.offset.height * movement)
                    var drawing = frame.context
                    drawing.opacity = opacity
                    drawing.translateBy(x: start.x + offset.width * toward, y: start.y + offset.height)
                    drawing.rotate(by: pose.turn)
                    drawing.scaleBy(x: particle.scale, y: particle.scale)
                    drawing.draw(symbols[(burst.id + index) % symbols.count], at: .zero)
                }
            })
    }

    public func emitRings(
        in shape: some InsettableShape, style: some ShapeStyle = .tint, lineWidth: CGFloat? = nil, count: Int = 1, reach: CGFloat = 24, duration: TimeInterval = 0.9, interval: TimeInterval = 0.2,
        limit: Int = 6, opacity: Double? = nil, fillOpacity: Double = 0.35,
        expansion: UnitCurve = .bezier(startControlPoint: UnitPoint(x: 1.0 / 3, y: 1), endControlPoint: UnitPoint(x: 2.0 / 3, y: 1)),
        fade: UnitCurve = .bezier(startControlPoint: UnitPoint(x: 1.0 / 3, y: 2.0 / 3), endControlPoint: UnitPoint(x: 2.0 / 3, y: 1)), trigger: some Equatable, isBehind: Bool = true,
        fallback: Motion.Fallback = .fade
    ) -> some View {
        let rings = max(1, count)
        let interval = interval.nonnegativeFinite ?? 0
        let reach = reach.isFinite ? reach : 0
        let lineWidth = lineWidth?.nonnegativeFinite
        let room = max(0, reach) + (lineWidth ?? 0)
        let opacity = min(1, max(0, opacity ?? (lineWidth == nil ? fillOpacity : 1)))
        let delay = interval * Double(rings - 1)
        let lifetime = duration.positiveFinite.map { $0 + delay } ?? 0
        return modifier(
            ParticleEmitterModifier(trigger: trigger, limit: limit, lifetime: lifetime, room: room.nonnegativeFinite ?? 0, isBehind: isBehind, fallback: fallback, symbols: EmptyView()) {
                frame, _, age in
                let direction = shape.layoutDirectionBehavior.transform(in: frame.bounds, for: frame.context.environment.layoutDirection)
                let phases = (0..<rings).lazy.map { (age - interval * Double($0)) / duration }
                phases.drop { $0 >= 1 }.prefix { $0 > 0 }.forEach { progress in
                    let grown: Double = frame.travels ? expansion.value(at: progress) : 0.5
                    let path = shape.inset(by: -reach * CGFloat(grown)).path(in: frame.bounds).applying(direction)
                    var drawing = frame.context
                    drawing.opacity = opacity * (1 - fade.value(at: progress))
                    switch lineWidth {
                    case let width?: drawing.stroke(path, with: .style(style), lineWidth: width * CGFloat(1 - progress))
                    case nil: drawing.fill(path, with: .style(style))
                    }
                }
            })
    }

    public func emitterLayer() -> some View {
        environment(\.hasParticleEmitterLayer, true).overlayPreferenceValue(ReportedFlights.self) { flights in
            GeometryReader { proxy in
                ForEach(flights) { flight in
                    let frame = proxy[flight.bounds]
                    flight.drawing.frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
                }
            }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false)
        }.transformPreference(ReportedFlights.self) { flights in flights = [] }
    }
}
