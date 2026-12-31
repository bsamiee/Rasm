internal import Clocks
public import CoreGraphics
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Emission: Equatable, Sendable {
    public static let spray = Self()
    public static let rise = Self(count: 1, spread: .zero, distance: 50...60, sway: 20, turn: .degrees(10), scale: 1...1.2)

    public var count: Int = 11
    public var origin: UnitPoint = .center
    public var heading: Angle = .degrees(-90)
    public var spread: Angle = .degrees(45)
    public var distance: ClosedRange<CGFloat> = 40...90
    public var sway: CGFloat = 0
    public var turn: Angle = .degrees(30)
    public var scale: ClosedRange<CGFloat> = 0.5...1.2
    public var flight: Spring = .smooth(duration: 1.15)
    public var limit: Int = 6

    func particles(of burst: Int) -> [Particle] { (0..<max(0, count)).map { index in Particle(index, of: burst, in: self) } }

    static func opacity(at progress: Double) -> Double { 1 - pow(2 * progress - 1, 4) }
}

struct Particle: Equatable, Sendable {
    private let travel: SIMD2<Double>
    private let sway: SIMD2<Double>
    private let lean: Angle
    let scale: CGFloat

    fileprivate init(_ index: Int, of burst: Int, in emission: Emission) {
        let draw = Self.draw(UInt64(truncatingIfNeeded: burst &* emission.count &+ index))
        let share: Double = emission.count > 1 ? Double(index) / Double(emission.count - 1) - 0.5 : 0
        let bearing = (emission.heading + emission.spread * share).radians
        let toward = SIMD2(cos(bearing), sin(bearing))
        travel = toward * Double(emission.distance.lowerBound + (emission.distance.upperBound - emission.distance.lowerBound) * draw.x)
        sway = SIMD2(-toward.y, toward.x) * Double(emission.sway) * (2 * draw.y - 1)
        lean = emission.turn * (2 * draw.z - 1)
        scale = emission.scale.lowerBound + (emission.scale.upperBound - emission.scale.lowerBound) * draw.w
    }

    func pose(at progress: Double) -> (offset: CGSize, turn: Angle, opacity: Double) {
        let offset = travel * progress + sway * (sin(1.4 * Double.pi * progress) * progress)
        return (CGSize(width: offset.x, height: offset.y), lean * progress, Emission.opacity(at: progress))
    }

    private static func draw(_ number: UInt64) -> SIMD4<Double> {
        let steps: [(shift: UInt64, factor: UInt64)] = [(30, 0xBF58_476D_1CE4_E5B9), (27, 0x94D0_49BB_1331_11EB), (31, 1)]
        let mixed = steps.reduce(number &* 0x9E37_79B9_7F4A_7C15) { bits, step in (bits ^ (bits >> step.shift)) &* step.factor }
        let parts = SIMD4<UInt64>(mixed, mixed >> 16, mixed >> 32, mixed >> 48)
        return SIMD4<Double>(SIMD4<UInt16>(truncatingIfNeeded: parts)) / 65_536
    }
}

struct Bursts: Equatable {
    struct Burst: Identifiable, Equatable {
        let id: Int
        let start: AnyClock<Duration>.Instant
        let deadline: AnyClock<Duration>.Instant
        let particles: [Particle]
    }

    private(set) var flying: ArraySlice<Burst> = []
    private var count = 0

    var deadline: AnyClock<Duration>.Instant? { flying.lazy.map(\.deadline).min() }

    mutating func launch(at now: AnyClock<Duration>.Instant, lasting lifetime: TimeInterval?, particles: (Int) -> [Particle]) {
        count += 1
        flying += lifetime.map { lifetime in [Burst(id: count, start: now, deadline: now.advanced(by: .seconds(lifetime)), particles: particles(count))] } ?? []
    }

    mutating func keep(_ limit: Int) { flying = flying.suffix(max(1, limit)) }
    mutating func retire(at now: AnyClock<Duration>.Instant) { flying.removeAll { burst in burst.deadline <= now } }
}

private struct Flight<Symbols: View>: View {
    @Environment(\.renderActivity) private var activity

    let bursts: ArraySlice<Bursts.Burst>
    let clock: AnyClock<Duration>
    let room: CGFloat
    let draw: (GraphicsContext, CGRect, Bursts.Burst, TimeInterval) -> Void
    let symbols: Symbols

    var body: some View {
        TimelineView(.animation(minimumInterval: activity.frameInterval, paused: activity.isPaused)) { _ in
            Canvas { context, size in
                let (now, bounds) = (clock.now, CGRect(origin: .zero, size: size).insetBy(dx: room, dy: room))
                bursts.forEach { burst in draw(context, bounds, burst, burst.start.duration(to: now) / .seconds(1)) }
            } symbols: {
                symbols
            }
        }.padding(-room).allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct EmissionModifier<Trigger: Equatable, Symbols: View>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.hasEmissionLayer) private var hasLayer

    @State private var bursts = Bursts()
    @State private var clock = AnyClock(ContinuousClock())

    let trigger: Trigger
    let limit: Int
    let lifetime: TimeInterval
    let room: CGFloat
    let isBehind: Bool
    var particles: (Int) -> [Particle] = { _ in [] }
    let symbols: Symbols
    let draw: (GraphicsContext, CGRect, Bursts.Burst, TimeInterval, Bool) -> Void

    private var flight: Flight<Symbols>? {
        let travels = policy.permitsMotion
        return bursts.flying.isEmpty
            ? nil : Flight(bursts: bursts.flying, clock: clock, room: room, draw: { context, bounds, burst, age in draw(context, bounds, burst, age, travels) }, symbols: symbols)
    }

    func body(content: Content) -> some View {
        let isShown = isEnabled && policy.permitsCrossfade
        content.overlay { hasLayer || isBehind ? nil : flight }.background { hasLayer || !isBehind ? nil : flight }.background {
            hasLayer ? flight.map { flight in FlightReport(drawing: flight) } : nil
        }.onChange(of: trigger) {
            bursts.launch(at: clock.now, lasting: isShown && !activity.isPaused ? lifetime.positiveFinite : nil, particles: particles)
            bursts.keep(limit)
        }.onChange(of: limit) { bursts.keep(limit) }.onChange(of: isShown) { bursts = isShown ? bursts : Bursts() }.task(id: bursts.deadline) {
            do {
                try await clock.sleep(until: bursts.deadline ?? clock.now)
                bursts.retire(at: clock.now)
            } catch { return }
        }
    }
}

private struct FlightReport<Drawing: View>: View {
    @Environment(\.font) private var font
    @Environment(\.configuredTheme) private var theme
    @Environment(\.themeAccent) private var accent
    @Environment(\.layoutDirection) private var direction
    @Environment(\.renderActivity) private var activity

    @Namespace private var id

    let drawing: Drawing

    var body: some View {
        Color.clear.anchorPreference(key: ReportedFlights.self, value: .bounds) { bounds in
            [
                ReportedFlight(
                    id: id, bounds: bounds,
                    drawing: drawing.environment(\.font, font).environment(\.configuredTheme, theme).environment(\.themeAccent, accent).environment(\.layoutDirection, direction).environment(
                        \.renderActivity, activity))
            ]
        }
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

extension EnvironmentValues { @Entry fileprivate var hasEmissionLayer = false }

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
    public func emit(_ emission: Emission = .spray, trigger: some Equatable, @ContentBuilder particles: () -> some View) -> some View {
        modifier(
            EmissionModifier(
                trigger: trigger, limit: emission.limit, lifetime: emission.flight.settlingDuration(target: 1.0, epsilon: 0.04), room: max(0, emission.distance.upperBound) + abs(emission.sway),
                isBehind: false, particles: emission.particles(of:), symbols: Group(subviews: particles()) { views in ForEach(views.enumerated(), id: \.element.id) { index, view in view.tag(index) } }
            ) { context, bounds, burst, age, travels in
                let symbols = context.symbols
                let toward: CGFloat = context.environment.layoutDirection == .rightToLeft ? -1 : 1
                let start = CGPoint(x: bounds.midX + bounds.width * (emission.origin.x - 0.5) * toward, y: bounds.minY + bounds.height * emission.origin.y)
                let flown: Double = emission.flight.value(target: 1.0, time: age)
                let progress = min(1, max(0, flown))
                burst.particles.prefix(symbols.isEmpty ? 0 : travels ? .max : 1).enumerated().forEach { index, particle in
                    let pose = particle.pose(at: travels ? progress : 0.5)
                    let offset = travels ? pose.offset : .zero
                    var drawing = context
                    drawing.opacity = travels ? pose.opacity : Emission.opacity(at: progress)
                    drawing.translateBy(x: start.x + offset.width * toward, y: start.y + offset.height)
                    drawing.rotate(by: pose.turn)
                    drawing.scaleBy(x: particle.scale, y: particle.scale)
                    drawing.draw(symbols[(burst.id + index) % symbols.count], at: .zero)
                }
            })
    }

    public func emitRings(
        in shape: some InsettableShape, style: some ShapeStyle = .tint, lineWidth: CGFloat? = nil, count: Int = 1, reach: CGFloat = 24, duration: TimeInterval = 0.9, interval: TimeInterval = 0.2,
        limit: Int = 6, trigger: some Equatable
    ) -> some View {
        let rings = max(1, count)
        return modifier(
            EmissionModifier(
                trigger: trigger, limit: limit, lifetime: duration > 0 ? duration + interval * Double(rings - 1) : 0, room: max(0, reach) + (lineWidth ?? 0), isBehind: true, symbols: EmptyView()
            ) { context, bounds, _, age, travels in
                let direction = shape.layoutDirectionBehavior.transform(in: bounds, for: context.environment.layoutDirection)
                (0..<rings).forEach { ring in
                    let progress = min(1, max(0, (age - interval * Double(ring)) / duration))
                    let grown: Double = travels ? 1 - pow(1 - progress, 3) : 0.5
                    let path = shape.inset(by: -reach * CGFloat(grown)).path(in: bounds).applying(direction)
                    let fade: Double = progress > 0 ? pow(1 - progress, 2) : 0
                    var drawing = context
                    drawing.opacity = lineWidth == nil ? 0.35 * fade : fade
                    switch lineWidth {
                    case let width?: drawing.stroke(path, with: .style(style), lineWidth: width * CGFloat(1 - progress))
                    case nil: drawing.fill(path, with: .style(style))
                    }
                }
            })
    }

    public func emissionLayer() -> some View {
        environment(\.hasEmissionLayer, true).overlayPreferenceValue(ReportedFlights.self) { flights in
            GeometryReader { proxy in
                ForEach(flights) { flight in
                    let frame = proxy[flight.bounds]
                    flight.drawing.frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
                }
            }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false)
        }.transformPreference(ReportedFlights.self) { flights in flights = [] }
    }
}
