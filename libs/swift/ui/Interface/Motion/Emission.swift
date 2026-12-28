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

    func particle(_ index: Int, of burst: Int, at progress: Double) -> (offset: CGSize, turn: Angle, scale: CGFloat, opacity: Double) {
        let draw = Self.draw(UInt64(truncatingIfNeeded: burst &* max(count, 1) &+ index))
        let share: Double = count > 1 ? Double(index) / Double(count - 1) - 0.5 : 0
        let bearing = (heading + spread * share).radians
        let (cosine, sine) = (CGFloat(cos(bearing)), CGFloat(sin(bearing)))
        let reach: CGFloat = distance.lowerBound + (distance.upperBound - distance.lowerBound) * CGFloat(draw.x)
        let swing: Double = sin(1.4 * Double.pi * progress) * progress * (2 * draw.y - 1)
        let (along, across) = (reach * CGFloat(progress), sway * CGFloat(swing))
        let size: CGFloat = scale.lowerBound + (scale.upperBound - scale.lowerBound) * CGFloat(draw.w)
        let lean: Double = (2 * draw.z - 1) * progress
        return (CGSize(width: along * cosine - across * sine, height: along * sine + across * cosine), turn * lean, size, Self.opacity(at: progress))
    }

    static func opacity(at progress: Double) -> Double { 1 - pow(2 * progress - 1, 4) }

    private static func draw(_ number: UInt64) -> SIMD4<Double> {
        let steps: [(shift: UInt64, factor: UInt64)] = [(30, 0xBF58_476D_1CE4_E5B9), (27, 0x94D0_49BB_1331_11EB), (31, 1)]
        let mixed = steps.reduce(number &* 0x9E37_79B9_7F4A_7C15) { bits, step in (bits ^ (bits >> step.shift)) &* step.factor }
        let parts = SIMD4<UInt64>(mixed, mixed >> 16, mixed >> 32, mixed >> 48)
        return SIMD4<Double>(SIMD4<UInt16>(truncatingIfNeeded: parts)) / 65_536
    }
}

private struct Burst: Equatable {
    let id: Int
    let start: Date
}

private struct Flight<Symbols: View>: View {
    @Environment(\.renderActivity) private var activity
    @Binding var bursts: [Burst]

    let lifetime: TimeInterval
    let room: CGFloat
    let draw: (GraphicsContext, CGRect, [(id: Int, age: TimeInterval)]) -> Void
    let symbols: Symbols

    var body: some View {
        TimelineView(.animation(minimumInterval: activity.frameInterval, paused: activity.isPaused)) { frame in
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: room, dy: room)
                draw(context, bounds, bursts.map { burst in (burst.id, max(0, frame.date.timeIntervalSince(burst.start))) })
            } symbols: {
                symbols
            }
        }.padding(-room).allowsHitTesting(false).accessibilityHidden(true).task(id: bursts.last) { bursts = (try? await Task.sleep(for: .seconds(lifetime))) == nil ? bursts : [] }
    }
}

private struct EmissionModifier<Trigger: Equatable, Symbols: View>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.hasEmissionLayer) private var hasLayer
    @State private var bursts: [Burst] = []
    @State private var count = 0

    let trigger: Trigger
    let limit: Int
    let lifetime: TimeInterval
    let room: CGFloat
    let isBehind: Bool
    let symbols: Symbols
    let draw: (GraphicsContext, CGRect, [(id: Int, age: TimeInterval)], Bool) -> Void

    func body(content: Content) -> some View {
        content.overlay { hasLayer || isBehind ? nil : flight }.background { hasLayer || !isBehind ? nil : flight }.background {
            hasLayer ? flight.map { flight in FlightReport(drawing: flight) } : nil
        }.onChange(of: trigger) {
            count += 1
            let launched = policy.permitsCrossfade && !activity.isPaused ? [Burst(id: count, start: .now)] : []
            bursts = Array((bursts + launched).suffix(max(1, limit)))
        }
    }

    private var flight: Flight<Symbols>? {
        let travels = policy.permitsMotion
        return bursts.isEmpty ? nil : Flight(bursts: $bursts, lifetime: lifetime, room: room, draw: { context, bounds, flying in draw(context, bounds, flying, travels) }, symbols: symbols)
    }
}

private struct FlightReport<Drawing: View>: View {
    @Environment(\.font) private var font
    @Environment(\.configuredTheme) private var theme
    @Environment(\.layoutDirection) private var direction
    @Namespace private var id

    let drawing: Drawing

    var body: some View {
        Color.clear.anchorPreference(key: ReportedFlights.self, value: .bounds) { bounds in
            [ReportedFlight(id: id, bounds: bounds, drawing: drawing.environment(\.font, font).environment(\.configuredTheme, theme).environment(\.layoutDirection, direction))]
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
                isBehind: false, symbols: Group(subviews: particles()) { views in ForEach(views.enumerated(), id: \.element.id) { index, view in view.tag(index) } }
            ) { context, bounds, bursts, travels in
                let symbols = context.symbols
                let toward: CGFloat = context.environment.layoutDirection == .rightToLeft ? -1 : 1
                let start = CGPoint(x: bounds.midX + bounds.width * (emission.origin.x - 0.5) * toward, y: bounds.minY + bounds.height * emission.origin.y)
                let flying = symbols.isEmpty ? 0 : travels ? max(0, emission.count) : 1
                bursts.forEach { burst in
                    let flown: Double = emission.flight.value(target: 1.0, time: burst.age)
                    let progress = min(1, max(0, flown))
                    (0..<flying).forEach { index in
                        let particle = emission.particle(index, of: burst.id, at: travels ? progress : 0.5)
                        let offset = travels ? particle.offset : .zero
                        var drawing = context
                        drawing.opacity = travels ? particle.opacity : Emission.opacity(at: progress)
                        drawing.translateBy(x: start.x + offset.width * toward, y: start.y + offset.height)
                        drawing.rotate(by: particle.turn)
                        drawing.scaleBy(x: particle.scale, y: particle.scale)
                        drawing.draw(symbols[(burst.id + index) % symbols.count], at: .zero)
                    }
                }
            })
    }

    public func emitRings(
        in shape: some InsettableShape, style: some ShapeStyle = .tint, lineWidth: CGFloat? = nil, count: Int = 1, reach: CGFloat = 24, duration: TimeInterval = 0.9, interval: TimeInterval = 0.2,
        limit: Int = 6, trigger: some Equatable
    ) -> some View {
        let rings = max(1, count)
        return modifier(
            EmissionModifier(trigger: trigger, limit: limit, lifetime: duration + interval * Double(rings - 1), room: max(0, reach) + (lineWidth ?? 0), isBehind: true, symbols: EmptyView()) {
                context, bounds, bursts, travels in
                bursts.forEach { burst in
                    (0..<rings).forEach { ring in
                        let age = burst.age - interval * Double(ring)
                        let progress = min(1, max(0, age / duration))
                        let grown: Double = travels ? 1 - pow(1 - progress, 3) : 0.5
                        let path = shape.inset(by: -reach * CGFloat(grown)).path(in: bounds)
                        let fade: Double = progress > 0 ? pow(1 - progress, 2) : 0
                        var drawing = context
                        drawing.opacity = lineWidth == nil ? 0.35 * fade : fade
                        switch lineWidth {
                        case let width?: drawing.stroke(path, with: .style(style), lineWidth: width * CGFloat(1 - progress))
                        case nil: drawing.fill(path, with: .style(style))
                        }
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
