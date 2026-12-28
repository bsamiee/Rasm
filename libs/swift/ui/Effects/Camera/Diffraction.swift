internal import Algorithms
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
    public enum Size: Equatable, Sendable {
        case ring(EffectLength)
        case lens(Lens_focus)
    }

    public var size: Size = .ring(.share(2.0 / 1080))
    public var reach: EffectLength = .share(32.0 / 1080)
    public var look: imaging_diffraction = .needles
    public var closing: imaging_iris_closing = .init()
    public var share: Float = 1
    public var threshold: Float = 0

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.size, lhs.reach, lhs.share, lhs.threshold) == (rhs.size, rhs.reach, rhs.share, rhs.threshold) && identical(lhs.look, rhs.look) && identical(lhs.closing, rhs.closing)
    }

    private var spreading: Float { min(max(share, 0), 1) }

    private func star(over height: Double, in frame: EffectFrame) -> imaging_diffraction {
        let pixel = Double(frame.context.pixelLength)
        let (radius, stop) =
            switch size {
            case .ring(let length): (Float(max(frame.points(length), 0) / pixel), Float(1))
            case .lens(let focus): (imaging_diffraction_radius(focus, Float(height / pixel)), focus.f_number)
            }
        var star = look
        (star.radius, star.iris) = (radius, imaging_iris_closed(look.iris, closing, stop))
        return star
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let star = star(over: Double(frame.bounds.height), in: frame)
        let (iris, pixel) = (star.iris, Double(frame.context.pixelLength))
        let rays = iris.rays(most: Int(imaging_diffraction_ray_limit), sharing: spreading)
        let reach = max(frame.points(reach), 0)
        let across = reach * Double(iris.squeeze)
        let count = Int(min(Double(frame.reads(passes: rays.count)), ceil(max(across, reach) / (2 * pixel))))
        let step = reach / Double(max(1, count))
        let spectrum = SIMD3(656.28, 546.07, 486.13)
        let scale = SIMD3<Double>.one + (spectrum / spectrum.y - 1) * Double(min(max(star.dispersion, 0), 1))
        let frequency = SIMD3(repeating: Double(airy_zero) / (max(Double(star.radius), 1) * pixel)) / scale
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
        let samples = profile.enumerated().map { index, energy in SIMD4(energy / total, Float((Double(index) + 0.5) * step)) }
        let record = imaging_diffraction_view(rays: UInt32(rays.count), taps: UInt32(count), threshold: max(threshold, 0))
        return EffectDraw(
            CameraFunction.star, record, payload: Data(elements: samples + rays), reach: CGSize(width: across, height: reach), inlineFailure: lens_glass_clear(star.glass) ? nil : .textureInputs)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let side = 2 * Int(min((max(frame.points(reach), 0) / Double(frame.context.pixelLength)).rounded(.up), 4096)) + 1
        var star = star(over: Double(frame.context.size(of: source).height), in: frame)
        star.gamut = frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding.primaries.gamut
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
    fileprivate func rays(most: Int, sharing share: Float) -> [SIMD4<Float>] {
        let isRound = roundness >= 1
        let (count, strays) = isRound ? (most, SIMD2<Double>.zero) : (Int(max(3, blades)), SIMD2(Double(skew), Double(play)))
        let sector = 2 * Double.pi / Double(count)
        let edges = (0..<count).map { index in
            let word = mixed_word(seed ^ mixed_word(UInt32(index) + 1))
            let strayed = strays * (SIMD2(Double(word & 0xFFFF), Double(word >> 16)) / 32767.5 - 1)
            return (angle: sector * (Double(index) + 0.5) - Double(rotation) + strayed.x, distance: 1 + strayed.y)
        }
        let energies = edges.indices.map { index in
            let edge = edges[index]
            let length = [edges[(index + 1) % count], edges[(index + count - 1) % count]].reduce(0.0) { held, beside in
                let between = max(abs(remainder(beside.angle - edge.angle, 2 * .pi)), sector / 8)
                return held + max((beside.distance - edge.distance * cos(between)) / sin(between), 0)
            }
            return length * length
        }
        let isPaired = isRound || strays == .zero && count.isMultiple(of: 2)
        let ways = product(isPaired ? [0] : [0, Double.pi], edges.indices).map { way, index in
            let angle = edges[index].angle + way
            return SIMD3(Float(cos(angle)) * squeeze, Float(sin(angle)), Float(energies[index]))
        }
        let kept = min(ways.count, most)
        let rays = (0..<kept).map { index in ways[index * ways.count / kept] }
        let whole = rays.reduce(Float.leastNormalMagnitude) { held, ray in held + ray.z }
        return rays.map { ray in SIMD4(ray.x, ray.y, share * ray.z / whole, 0) }
    }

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
