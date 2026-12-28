public import CoreGraphics
public import Effects
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import Synchronization
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelChart: Sendable {
    public var frame: ChartFrame
    public var layers: [any ChartLayer]
    public var plane: ModelPlane
    public var size: SIMD2<Double>
    public var page: CGSize
    public var opacity: Float = 1
    public var hidden: Float = 0
    public var back: Float = 1

    fileprivate func draws(as other: Self) -> Bool { frame == other.frame && page == other.page && layers.elementsEqual(other.layers) { one, other in one.equals(other) } }
}

extension ModelChart: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.plane, lhs.size, lhs.opacity, lhs.hidden, lhs.back) == (rhs.plane, rhs.size, rhs.opacity, rhs.hidden, rhs.back) && lhs.draws(as: rhs)
    }
}

public struct ModelReading: Sendable {
    public let chart: Int
    public let hit: ChartHit
    public let position: SIMD3<Double>
}

private final class ChartPicture: Sendable {
    let texture: any MTLTexture
    private let drawn = Mutex<(chart: ModelChart, context: EffectContext)?>(nil)

    init(_ texture: any MTLTexture) { self.texture = texture }

    func shows(_ chart: ModelChart, in context: EffectContext) -> Bool { drawn.withLock { held in held.map { held in held.chart.draws(as: chart) && held.context.isContentEqual(to: context) } ?? false } }

    func hold(_ chart: ModelChart, in context: EffectContext) { drawn.withLock { held in held = (chart, context) } }
}

// --- [DRAWING] -------------------------------------------------------------------------

extension SurfacePicture {
    func hung(
        _ chart: ModelChart, before nearest: (any MTLTexture)?, over scene: any MTLTexture, into picture: any MTLTexture, session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) {
        let density = chart.density(from: camera, height: picture.height)
        let (width, height) = (Int((chart.page.width * density).rounded(.up)), Int((chart.page.height * density).rounded(.up)))
        let held = try session.resources(of: ChartPicture.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            ChartPicture(
                try allocator.texture(width: max(1, width), height: max(1, height), pixelFormat: .rgba16Float, label: "Viewport.Chart", usage: [.shaderRead, .shaderWrite, .renderTarget]))
        }
        let context = context.with { context in context.destination = .extendedLinearSRGB }
        switch held.shows(chart, in: context) {
        case true: ()
        case false:
            try chart.frame.encode(chart.layers, into: held.texture, size: chart.page, in: context, session: session, graph: &graph)
            graph.onSubmission(of: held) { held.hold(chart, in: context) }
        }
        let board = viewport_board(
            camera: try camera.view(of: picture), plane: chart.plane.record(from: camera.origin), size: SIMD2<Float>(chart.size), opacity: chart.opacity, hidden: chart.hidden, back: chart.back,
            bias: 0.002)
        let inputs = reading([SurfaceRole(viewport_board_role.picture): held.texture, SurfaceRole(viewport_board_role.scene): scene, SurfaceRole(viewport_board_role.nearest): nearest])
        try graph.encode(Pass.Plan(unsafe viewport_board_plan, board, reading: inputs, writing: [SurfaceRole(viewport_board_role.result): .texture(picture)], library: Self.library))
    }
}

extension ModelChart {
    private static let widest = 8192.0

    fileprivate func density(from camera: Camera, height: Int) -> Double {
        let ends = [plane.origin, plane.origin + plane.up * size.y].compactMap(camera.place(of:))
        let seen = ends.count == 2 ? min(simd_distance(ends[0], ends[1]), 1) * Double(height) : Double(height)
        let wanted = exp2(log2(max(seen, 1) / page.height).rounded(.up))
        return min(max(wanted, 0.5), 8, Self.widest / max(page.width, page.height))
    }

    var middle: SIMD3<Double> { plane.origin + (plane.across * size.x + plane.up * size.y) / 2 }

    fileprivate func met(from start: SIMD3<Double>, along sight: SIMD3<Double>) -> (place: CGPoint, position: SIMD3<Double>, distance: Double)? {
        let distance = simd_dot(plane.origin - start, plane.normal) / simd_dot(sight, plane.normal)
        let position = start + sight * distance
        let share: SIMD2<Double> = SIMD2(simd_dot(position - plane.origin, plane.across), simd_dot(position - plane.origin, plane.up)) / size
        let isMet = distance.isFinite && distance > 0 && (0...1).contains(share.x) && (0...1).contains(share.y)
        return isMet ? (CGPoint(x: share.x * page.width, y: (1 - share.y) * page.height), position, distance) : nil
    }
}

// --- [READING] -------------------------------------------------------------------------

extension ModelScene {
    @concurrent public func reading(
        at place: SIMD2<Double>, from pose: CameraPose, width: Int, height: Int, through style: ModelStyle = ModelStyle(), on renderer: Renderer? = nil
    ) async throws(RenderingError) -> ModelReading? {
        let aspect = Double(width) / Double(height)
        let isParallel = pose.lens.isParallel
        let sight = isParallel ? pose.forward : pose.direction(at: place, aspect: aspect) ?? pose.forward
        let start = isParallel ? pose.point(at: place, aspect: aspect) - pose.forward * pose.distance : pose.eye
        let met = charts.enumerated().compactMap { index, chart in chart.met(from: start, along: sight).map { met in (index: index, chart: chart, met: met) } }.min { one, other in
            one.met.distance < other.met.distance
        }
        switch met {
        case let found?:
            let surface = try await hits(at: place, from: pose, width: width, height: height, through: style).first
            let isBefore = surface.map { surface in found.met.distance <= simd_dot(surface.position - start, sight) * 1.002 } ?? true
            let hit = try await isBefore || found.chart.hidden > 0 ? found.chart.frame.hit(at: found.met.place, of: found.chart.layers, size: found.chart.page, on: renderer) : nil
            return hit.map { hit in ModelReading(chart: found.index, hit: hit, position: found.met.position) }
        case nil: return nil
        }
    }
}
