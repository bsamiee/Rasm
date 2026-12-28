internal import CoreGraphics
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Diffraction: RenderedEffect {
    public var radius: EffectLength = .share(2.0 / 1080)
    public var reach: EffectLength = .share(32.0 / 1080)
    public var pupil: Lens_pupil = Lens_pupil(blades: 6, rotation: .degrees(60), roundness: 0)
    public var glass: Lens_glass = .clear
    public var dispersion: Float = 1
    public var share: Float = 1
    public var threshold: Float = 0

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.radius, lhs.reach, lhs.pupil, lhs.dispersion, lhs.share, lhs.threshold) == (rhs.radius, rhs.reach, rhs.pupil, rhs.dispersion, rhs.share, rhs.threshold)
            && identical(lhs.glass, rhs.glass)
    }

    private var spreading: Float { min(max(share, 0), 1) }
    private var isEven: Bool { pupil.iris.skew == 0 && pupil.iris.play == 0 && lens_glass_clear(glass) }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let iris = pupil.closed().iris
        let sides = Int(iris.blades)
        let mostRays = Int(imaging_diffraction_ray_limit)
        let spokes = iris.roundness == 1 ? mostRays : sides << (sides % 2)
        let rays = min(spokes, mostRays)
        let reach = max(frame.points(reach), 0)
        let across = reach * Double(iris.squeeze)
        let count = Int(min(Double(frame.reads(passes: rays)), ceil(max(across, reach) / (2 * frame.context.pixelLength))))
        let step = reach / Double(max(1, count))
        let spectrum = SIMD3(656.28, 546.07, 486.13)
        let scale = SIMD3<Double>.one + (spectrum / spectrum.y - 1) * Double(min(max(dispersion, 0), 1))
        let frequency = SIMD3(repeating: Double(airy_zero) / max(frame.points(radius), frame.context.pixelLength)) / scale
        let edges = iris.projectedEdges(phase: reach * frequency.max())
        let obstruction = Double(iris.obstruction)
        func amplitude(_ frequency: Double) -> SIMD2<Double> {
            edges.reduce(SIMD2<Double>.zero) { sum, edge in
                let (phase, sweep) = (frequency * edge.x, frequency * edge.y)
                let slit = sweep == 0 ? 1 : sin(sweep) / sweep
                return sum + SIMD2(cos(phase), sin(phase)) * (edge.z * slit)
            }
        }
        func power(_ frequency: Double) -> Float {
            let blocked = obstruction > 0 ? obstruction * amplitude(frequency * obstruction) : .zero
            let open = (amplitude(frequency) - blocked) / frequency
            return Float((open * open).sum())
        }
        let profile = (0..<count).map { index in
            let phase = frequency * ((Double(index) + 0.5) * step)
            return SIMD3(power(phase.x), power(phase.y), power(phase.z))
        }
        let total = profile.reduce(SIMD3<Float>(repeating: .leastNormalMagnitude), +)
        let samples = profile.enumerated().map { index, energy in SIMD4(energy / total * (spreading / Float(rays)), Float((Double(index) + 0.5) * step)) }
        let start = iris.roundness == 1 ? 0 : Double.pi / Double(sides) - Double(iris.rotation)
        let axes = (0..<rays).map { index in
            let angle = start + Double(index * spokes / rays) * 2 * .pi / Double(spokes)
            return SIMD4(Float(cos(angle)) * iris.squeeze, Float(sin(angle)), 0, 0)
        }
        let record = imaging_diffraction_view(rays: UInt32(rays), taps: UInt32(count), threshold: max(threshold, 0))
        return EffectDraw(
            CameraFunction.star, record, payload: Data(elements: samples + axes), reach: CGSize(width: across, height: reach), inlineFailure: isEven ? nil : .textureInputs)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let pixels = { (length: EffectLength) in max(frame.points(length) / Double(frame.context.pixelLength), 0) }
        let side = 2 * Int(min(pixels(reach).rounded(.up), 4096)) + 1
        let star = imaging_diffraction(
            iris: pupil.closed().iris, glass: glass, radius: Float(max(pixels(radius), 1)), dispersion: min(max(dispersion, 0), 1),
            gamut: frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding.primaries.gamut)
        let version = star.version
        let spread = try textures.session.resources(of: Self.self, for: (version, side), in: graph) { allocator throws(RenderingError) in
            PreparedTextures([try allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Diffraction.Star")])
        }
        try spread.fill(in: &graph, label: "Diffraction.Star", [.plan(star.plan(into: spread.textures[0]))])
        let convolution = imaging_convolution(
            width: UInt32(side), height: UInt32(side), across: .clamp, down: .clamp, threshold: max(threshold, 0), share: spreading, lanes: convolution_lanes_light)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(convolution.plan(of: input, spread: spread.textures[0], version: version, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Diffraction { public static var diffraction: Self { Self() } }

extension shading_color_primaries {
    fileprivate var gamut: metal_working_gamut {
        switch self {
        case .rec709: rec709_gamut
        case .display_p3: display_p3_gamut
        case .rec2020: rec2020_gamut
        case .acescg: acescg_gamut
        }
    }
}

extension metal_iris_parameters {
    fileprivate func projectedEdges(phase: Double) -> [SIMD3<Double>] {
        let sides = roundness == 1 ? Int(iris_most_blades) : Int(blades)
        let half = Double.pi / Double(sides)
        let chord = sin(half)
        let bend = Double(roundness)
        let root = sqrt(1 - bend * bend * chord * chord)
        let most = Int(iris_most_blades) / sides
        let segments = bend == 0 ? 1 : Int(min(Double(most), max(2, ceil(half * sqrt(phase * Double(circumradius))))))
        let points = (0...(sides * segments)).map { index in
            let (blade, part) = index.quotientAndRemainder(dividingBy: segments)
            let angle = 2 * half * Double(blade)
            let height = chord * (2 * Double(part) / Double(segments) - 1)
            let sag = bend * (chord * chord - height * height) / (root + sqrt(1 - bend * bend * height * height))
            let normal = SIMD2(cos(angle), sin(angle))
            return Double(circumradius) * ((cos(half) + sag) * normal + height * SIMD2(-normal.y, normal.x))
        }
        return zip(points, points.dropFirst()).map { a, b in SIMD3((a.x + b.x) / 2, (b.x - a.x) / 2, b.y - a.y) }
    }
}
