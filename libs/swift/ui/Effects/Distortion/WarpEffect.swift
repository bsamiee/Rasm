internal import Algorithms
public import CoreGraphics
public import EffectsLayout
public import Foundation
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case heatHaze = "heat_haze"
    case lens = "lens_warp"
    case planar = "planar_warp"
    case panorama = "panorama_warp"
    case panoramaPeriodic = "panorama_periodic"
    case edgeCurl = "edge_curl"
    case liquify
    case mesh = "mesh_warp"
    case twirl = "twirl_warp"
    case bulge = "bulge_warp"
    case wave = "wave_warp"
    case kaleidoscope = "kaleidoscope_warp"
    case polar
    case polarInverse = "polar_inverse"
    case shake = "shake_warp"
    case ripple
    case displacement
    case emboss
    case pixelSort = "pixel_sort"

    var usage: Shader.UsageType { .layerEffect }

    var moves: Bool { self != .emboss }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum WarpEffect: DrawnEffect, FiniteSurfaceEffect {
    internal static let rippleCapacity = Int(shader_ripple_capacity)

    public struct RippleWave: Hashable, Sendable {
        fileprivate let origin: SIMD2<Float>
        fileprivate let start: Double
        fileprivate let amplitude: Float
        fileprivate let frequency: Float
        fileprivate let speed: Float
        fileprivate let decay: Float
        fileprivate let damping: Double
        fileprivate let crest: Float?
        let lifetime: Range<Double>?

        public init(
            origin: CGPoint = .zero, startTime: TimeInterval = 0, amplitude: CGFloat = 8, frequency: CGFloat = 0.08, speed: CGFloat = 240, decay: CGFloat = 0.015, damping: Double = 0.9,
            crest: CGFloat? = nil, minimumDisplacement: CGFloat = 1 / 256
        ) {
            self.origin = SIMD2(Float(origin.x), Float(origin.y))
            start = startTime
            self.amplitude = Float(amplitude)
            self.frequency = Float(max(0.001, frequency))
            self.speed = Float(max(1, speed))
            self.decay = Float(max(0, decay))
            self.damping = damping
            self.crest = crest.map { min(1, max(0, Float($0))) }
            let end = startTime + log(Double(abs(self.amplitude)) / minimumDisplacement) / damping
            lifetime =
                startTime.isFinite && end.isFinite && end > startTime && damping > 0 && self.origin.x.isFinite && self.origin.y.isFinite && self.frequency.isFinite && self.speed.isFinite
                    && self.decay.isFinite ? startTime..<end : nil
        }
    }

    public struct Octaves: Hashable, Sendable {
        public var detail: Float
        public var roughness: Float
        public var lacunarity: Float

        public init(detail: Float = 2, roughness: Float = 0.5, lacunarity: Float = 2) {
            self.detail = detail
            self.roughness = roughness
            self.lacunarity = lacunarity
        }

        fileprivate var layout: NoiseOctaves { NoiseOctaves(detail: min(max(0, detail), 15), roughness: min(max(0, roughness), 1), lacunarity: max(1, lacunarity)) }
    }

    public struct Noise: Equatable, Sendable {
        public enum Basis: Equatable, Sendable {
            case perlin(fractal: FractalKind = .fbm, offset: Float = 0, gain: Float = 1)
            case voronoi(feature: VoronoiFeature = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0)
            case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero)
            case magic(depth: UInt32 = 2)
            case wave(kind: WaveKind = .bands, profile: WaveProfile = .sine, phase: Float = 0, detailScale: Float = 1)
            case white
        }

        public var basis: Basis
        public var octaves: Octaves
        public var distortion: Float
        public var dimensions: Int32
        public var drift: CGSize
        public var evolution: CGFloat

        public init(basis: Basis = .perlin(), octaves: Octaves = Octaves(), distortion: Float = 0, dimensions: Int32 = 3, drift: CGSize = .zero, evolution: CGFloat = 0) {
            self.basis = basis
            self.octaves = octaves
            self.distortion = distortion
            self.dimensions = dimensions
            self.drift = drift
            self.evolution = evolution
        }

        internal func layout(cell: CGSize, rise: CGFloat, evolution extra: CGFloat, time: Double) -> NoiseSourceParameters {
            let elapsed = Float(time)
            var source = NoiseSourceParameters()
            source.scaleX = max(.leastNormalMagnitude, Float(cell.width))
            source.scaleY = max(.leastNormalMagnitude, Float(cell.height))
            source.driftX = Float(drift.width) * elapsed
            source.driftY = Float(drift.height + rise) * elapsed
            source.evolution = Float(evolution + extra) * elapsed
            source.octaves = octaves.layout
            source.distortion = max(0, distortion)
            source.dimensions = min(max(1, dimensions), 4)
            switch basis {
            case .perlin(let fractal, let offset, let gain):
                source.basis = .perlin
                source.perlin = PerlinParameters(fractal: fractal, offset: offset, gain: gain)
            case .voronoi(let feature, let exponent, let randomness, let smoothness):
                source.basis = .voronoi
                source.voronoi = VoronoiParameters(feature: feature, exponent: max(0.01, exponent), randomness: min(max(0, randomness), 1), smoothness: min(max(0, smoothness), 1))
            case .gabor(let frequency, let anisotropy, let orientation):
                source.basis = .gabor
                source.gabor = GaborParameters(frequency: max(0.01, frequency), anisotropy: min(max(0, anisotropy), 1), orientation: Float(orientation.radians))
            case .magic(let depth):
                source.basis = .magic
                source.magic = MagicParameters(depth: depth)
            case .wave(let kind, let profile, let phase, let detailScale):
                source.basis = .wave
                source.wave = WaveNoiseParameters(type: kind, profile: profile, phase: phase, detailScale: max(0.01, detailScale))
            case .white: source.basis = .white
            }
            return source
        }
    }

    /// Distances are measured in short sides of the frame.
    public struct Wave: Equatable, Sendable {
        public var profile: WaveProfile
        public var count: Int32
        public var wavelength: ClosedRange<Float>
        public var amplitude: ClosedRange<Float>
        public var amount: SIMD2<Float>
        public var direction: Angle
        public var spread: Angle
        public var phase: Float
        public var decay: Float
        public var turn: Angle
        public var radius: Float
        public var seed: Int32

        public init(
            profile: WaveProfile = .sine, count: Int32 = 3, wavelength: ClosedRange<Float> = 0.12...0.25, amplitude: ClosedRange<Float> = 0.5...1, amount: SIMD2<Float> = SIMD2(repeating: 0.006),
            direction: Angle = .zero, spread: Angle = .zero, phase: Float = 0, decay: Float = 1.8, turn: Angle = .zero, radius: Float = 0.75, seed: Int32 = 0
        ) {
            self.profile = profile
            self.count = count
            self.wavelength = wavelength
            self.amplitude = amplitude
            self.amount = amount
            self.direction = direction
            self.spread = spread
            self.phase = phase
            self.decay = decay
            self.turn = turn
            self.radius = radius
            self.seed = seed
        }

        /// An expanding circular wave.
        public static var ripple: Self { Self() }

        fileprivate func layout(scale: Float, elapsed: Double, rate: CGFloat) -> WaveParameters {
            WaveParameters(
                profile: profile, count: count, wavelength: SIMD2(wavelength.lowerBound, wavelength.upperBound), amplitude: SIMD2(amplitude.lowerBound, amplitude.upperBound), amount: amount * scale,
                direction: Float(direction.radians), spread: Float(spread.radians), shift: phase - Float(elapsed * rate), decay: max(0, decay), turn: Float(turn.radians), radius: max(0, radius),
                seed: SeedParameters(seed: seed, period: 0, stream: SeedStream.waveWarp.rawValue))
        }
    }

    public enum PanoramaProjection: Equatable, Sendable {
        case rectilinear(fieldOfView: Angle = .degrees(60))
        case equirectangular
        case cylindrical(sweep: Angle = .degrees(180), height: Float = 0)
        case equidistant(sweep: Angle = .degrees(180))
        case equisolid(sweep: Angle = .degrees(180), fullTurn: Float = 2 * 10.5 / 12)
        case mirrorBall
        case stereographic(sweep: Angle = .degrees(180))
        case panini(field: Angle = .degrees(60), distance: Float = 1, compression: Float = 0)

        fileprivate func layout(extent: SIMD2<Float>) -> ProjectionParameters? {
            let validExtent = extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0
            let aspect = extent.y / extent.x
            let mirrorRatio = min(extent.x, extent.y) / (4 * extent.x)
            func parameters(
                kind: ProjectionKind, upright: UInt32 = 0, across: TextureWrapMode = .transparentBlack, down: TextureWrapMode = .transparentBlack, center: SIMD2<Float> = .zero,
                size: SIMD2<Float> = .zero, sweep: Float = 0, focalRatio: Float = 0, panini: SIMD2<Float> = .zero
            ) -> ProjectionParameters {
                ProjectionParameters(
                    kind: kind, upright: upright, width: UInt32(min(extent.x.rounded(.up), Float(UInt32.max).nextDown)), height: UInt32(min(extent.y.rounded(.up), Float(UInt32.max).nextDown)),
                    across: across, down: down, center: center, size: size, hasDistortion: 0, distortion: LensDistortionParameters(), sweep: sweep, focalRatio: focalRatio, panini: panini, alpha: 0)
            }
            return switch self {
            case _ where !validExtent: nil
            case .rectilinear(let fieldOfView):
                {
                    let radians = fieldOfView.radians
                    let span = Float(2 * tan(0.5 * radians))
                    return radians.isFinite && radians > 0 && radians < .pi ? parameters(kind: .rectilinear, size: SIMD2(span, span * aspect)) : nil
                }()
            case .equirectangular: parameters(kind: .equirectangular, upright: 1, across: .periodic, down: .clamp)
            case .cylindrical(let sweep, let vertical):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 && vertical.isFinite ? parameters(kind: .cylindrical, upright: 1, center: SIMD2(0, vertical), size: SIMD2(radians, radians * aspect)) : nil
                }()
            case .equidistant(let sweep):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 ? parameters(kind: .equidistant, sweep: radians) : nil
                }()
            case .equisolid(let sweep, let fullTurn):
                {
                    let radians = Float(sweep.radians)
                    let ratio = fullTurn * mirrorRatio
                    return radians.isFinite && radians > 0 && radians <= 2 * .pi && ratio.isFinite && ratio > 0 && (0.5 / ratio).isFinite
                        ? parameters(kind: .equisolid, sweep: radians, focalRatio: ratio) : nil
                }()
            case .mirrorBall: parameters(kind: .equisolid, sweep: 2 * .pi, focalRatio: mirrorRatio)
            case .stereographic(let sweep):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 && radians < 2 * .pi ? parameters(kind: .stereographic, sweep: radians) : nil
                }()
            case .panini(let field, let distance, let compression):
                {
                    let half = Float(0.5 * field.radians)
                    let cosine = cos(half)
                    let sine = sin(half)
                    let horizontal = distance + cosine > 0 && distance * cosine + 1 > 0
                    let vertical = compression == 0 || (cosine > 0 && compression * sine * sine / (1 + cosine) + cosine > 0)
                    return half.isNormal && half > 0 && half < .pi && distance.isFinite && distance >= 0 && compression.isFinite && horizontal && vertical
                        ? parameters(kind: .panini, upright: 1, sweep: Float(field.radians), panini: SIMD2(distance, compression)) : nil
                }()
            }
        }
    }

    public enum SortAxis: CaseIterable, Sendable {
        case horizontal
        case vertical
    }

    public enum BrushMode: CaseIterable, Sendable {
        case push
        case pinch
        case twirl
    }

    public enum LensDirection: Equatable, Sendable {
        case distort
        case correct
    }

    public enum PolarConversion: Equatable, Sendable {
        case polarToRectangular
        case rectangularToPolar
    }

    case ripple(waves: [RippleWave] = [RippleWave()])

    /// Width, height, amplitude, and rise use the frame's short side as their unit.
    case heatVibration(
        amplitude: Varying = 0.004, cell: CGSize = CGSize(width: 0.05, height: 0.022), vertical: CGFloat = 0.35, rise: CGFloat = 0.35, evolution: CGFloat = 0.35, noise: Noise? = nil, seed: Int32 = 0)

    case waveEquation(_ waves: Wave = .ripple, rate: CGFloat = 0.8, center: UnitPoint = .center)
    case twirl(angle: Angle = .degrees(60), radius: CGFloat = 0.5, falloff: CGFloat = 1, arms: Int32 = 0, armOffset: Angle = .zero, center: UnitPoint = .center)
    case bulge(amount: CGFloat = 0.35, axes: SIMD2<Float> = .one, radius: CGFloat = 0.5, center: UnitPoint = .center)
    case kaleidoscope(mirrors: Int32 = 3, rotation: Angle = .degrees(90), zoom: CGFloat = 1, center: UnitPoint = .center)
    case polar(_ conversion: PolarConversion = .rectangularToPolar, center: UnitPoint = .center, feather: Angle = .degrees(12))
    case panorama(output: PanoramaProjection = .rectilinear(), input: PanoramaProjection = .rectilinear(), heading: Angle = .degrees(5), elevation: Angle = .zero, roll: Angle = .zero)

    /// The affine transform maps normalized output positions into the source.
    case affine(_ transform: CGAffineTransform = CGAffineTransform(a: 0.98, b: 0, c: 0, d: 0.98, tx: 0.01, ty: 0.01))
    case cornerPin(
        topLeft: UnitPoint = UnitPoint(x: 0.03, y: 0.02), topRight: UnitPoint = UnitPoint(x: 0.97, y: 0.02), bottomRight: UnitPoint = .bottomTrailing, bottomLeft: UnitPoint = .bottomLeading,
        inverse: Bool = false)

    /// Rates are in cycles per second and travel is a share of the frame's short side.
    case cameraShake(
        travel: SIMD2<Float> = SIMD2(repeating: 0.003), turn: Angle = .degrees(0.15), sway: Float = 0.8, tremor: Float = 5, tremorMix: Float = 0.25, coupling: Float = 0.5, zoom: Float = 1,
        octaves: Octaves = Octaves(), seed: Int32 = 0)

    /// A missing map reads the image's own luminance.
    case parametricDisplacement(strength: CGFloat = 14, map: Coverage? = .clouds(scale: 0.15))
    case lensWarp(k1: CGFloat = -0.18, k2: CGFloat = 0.04, p1: CGFloat = 0, p2: CGFloat = 0, k3: CGFloat = 0, zoom: CGFloat = 1, fit: CGFloat = 1, direction: LensDirection = .distort)
    case projectionReproject(tiltX: CGFloat = 0, tiltY: CGFloat = 0.15, zoom: CGFloat = 1)
    case curvedEdgeScroll(edgeBand: CGFloat = 0.18, curlPixels: CGFloat = 18, pinch: CGFloat = 0.015)
    case embossRelief(strength: CGFloat = 1.25, angle: Angle = .degrees(-45), grayMix: CGFloat = 0)
    case pixelSort(
        lowThreshold: CGFloat = 0.2, highThreshold: CGFloat = 0.85, spanLength: CGFloat? = nil, axis: SortAxis = .horizontal, descending: Bool = false, jitter: CGFloat = 0, seed: Int32 = 0,
        metric: SortMetric = .luma)
    case liquify(center: UnitPoint = .center, radius: CGFloat = 64, strength: CGFloat = 0.85, mode: BrushMode = .push, falloff: CGFloat = 2, pressure: CGFloat = 0.03, turn: Angle = .degrees(27))
    case meshDeform(offset: CGSize = .zero, bulge: CGFloat = 0.15, twist: Angle = .degrees(12))

    public static var underwater: Self { .heatVibration(amplitude: 0.015, cell: CGSize(width: 0.23, height: 0.11), vertical: 0.85, rise: 0.045, evolution: 0.24) }

    public static var oldGlass: Self { .heatVibration(amplitude: 0.009, cell: CGSize(width: 0.038, height: 0.21), vertical: 0.55, rise: 0, evolution: 0) }

    public var drivers: EffectDriver {
        switch self {
        case .ripple(let waves): waves.isEmpty ? [] : .clock
        case .heatVibration(let amplitude, _, _, let rise, let evolution, let noise, _):
            (amplitude.follows?.drivers ?? []).union(rise != 0 || evolution != 0 || (noise?.drift.width ?? 0) != 0 || (noise?.drift.height ?? 0) != 0 || (noise?.evolution ?? 0) != 0 ? .clock : [])
        case .waveEquation(_, let rate, _): rate != 0 ? .clock : []
        case .cameraShake(_, _, let sway, let tremor, _, _, _, _, _): sway != 0 || tremor != 0 ? .clock : []
        case .parametricDisplacement(_, let map): map?.drivers ?? []
        case .liquify: .drag
        case .lensWarp, .projectionReproject, .curvedEdgeScroll, .embossRelief, .pixelSort, .meshDeform, .twirl, .bulge, .kaleidoscope, .polar, .panorama, .affine, .cornerPin: []
        }
    }

    internal func animationWindows(in _: CGSize, budget _: EffectBudget) -> [Range<Double>]? { if case .ripple(let waves) = self { waves.compactMap(\.lifetime) } else { nil } }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try encode(source: source, image: image, destination: destination, context: context, budget: budget, session: ComputeEffectSession(device: graph.commandQueue.device), into: &graph) }

    private func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .pixelSort(let low, let high, let spanLength, let axis, let descending, let jitter, let seed, let metric)
        where isEnabled(context: context, budget: budget) && jitter.isFinite && (spanLength.map { $0.isFinite && $0 > 0 } ?? true):
            let device = graph.commandQueue.device
            try destination.validateWrite(inputs: [source, image].compactMap(\.self), device: device, matchingSize: false)
            try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
            try RenderingError.require(!source.isFramebufferOnly && !destination.isFramebufferOnly, .framebufferAccess)
            try RenderingError.require(source.storageMode != .memoryless && destination.storageMode != .memoryless, .storageMode(.memoryless))
            try RenderingError.require(session.device === device, .sameDevice)
            let pixel = Float(context.pixelLength)
            let vertical = axis == .vertical
            let lineLength = vertical ? source.height : source.width
            let lineCount = vertical ? source.width : source.height
            try RenderingError.require(pixel.isFinite && pixel > 0 && lineLength > 0 && lineLength <= 65_534 && lineCount > 0, .parameters)
            let record = Self.sortRecord(
                low: low, high: high, spanLength: spanLength, vertical: vertical, descending: descending, jitter: jitter, seed: seed, metric: metric, scale: Float(budget.sampleScale), pixel: pixel)
            let padded = max(DescendingKeySort.minimumLength, 1 << (Int.bitWidth - max(0, lineLength - 1).leadingZeroBitCount))
            let keys = try session.resources(of: Self.self, for: (lineCount, padded), in: graph) { () throws(RenderingError) in
                try device.buffer(of: SIMD2<UInt32>.self, count: lineCount * padded, label: "Warp.SortKeys")
            }
            graph.residency.retain(keys)
            let frame = EffectFrameRecord(context, in: destination.pixelFormat, size: MemoryLayout<PixelSortRecord>.size)
            let limit = EffectLimit(coverage: .whole, mix: 1, blend: .normal).record(at: context.time)
            let keyPass = EffectLibrary.pass(
                "pixel_sort_keys", textures: [source], buffers: [.buffer(keys), .value(frame), .value(record), .value(UInt32(padded))],
                grid: .threads(MTLSize(width: 32, height: lineCount, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)))
            let sortPasses = DescendingKeySort.passes(keys, length: padded, runs: lineCount) { kernel, arguments, grid in EffectLibrary.pass(kernel.function, buffers: arguments, grid: grid) }
            let gatherPass = EffectLibrary.pass(
                "pixel_sort_gather", textures: [destination, source, image], buffers: [.buffer(keys), .value(frame), .value(record), .value(limit), .value(UInt32(padded))])
            try EffectLibrary.encode([keyPass] + sortPasses + [gatherPass], into: &graph, label: "Effects.pixel_sort")
        default:
            let effect = isEnabled(context: context, budget: budget) ? draw(in: context.size(of: destination), context: context, budget: budget) : .unchanged
            try effect.encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let extent = SIMD2(Float(size.width), Float(size.height))
        let side = min(extent.x, extent.y)
        let pixel = Float(context.pixelLength)
        let diagonal = simd_length(extent)
        switch self {
        case .ripple(let waves):
            let live = Self.active(waves, scale: scale, time: context.time)
            return Self.drawn(.ripple, RippleRecord(live), reach: SIMD2(repeating: live.reduce(0) { total, wave in total + abs(wave.amplitude) }))
        case .heatVibration(let amplitude, let cell, let vertical, let rise, let evolution, let noise, let seed):
            let field = (noise ?? Noise()).layout(cell: cell, rise: rise, evolution: evolution, time: context.time)
            let record = HeatHazeRecord(
                amplitude: amplitude.record(at: context.time, scale: Double(scale)), source: field, seed: Self.seed(seed, stream: SeedStream.turbulence.rawValue), vertical: Float(vertical))
            let reach = abs(record.amplitude.value) * side * SIMD2(1, abs(record.vertical))
            return Self.drawn(.heatHaze, record, reach: reach, image: amplitude.follows?.picture?.image)
        case .waveEquation(let waves, let rate, let center) where waves.count >= 1 && waves.wavelength.lowerBound > 0 && waves.wavelength.upperBound > 0:
            let wave = waves.layout(scale: scale, elapsed: context.time, rate: rate)
            let reach = simd_abs(wave.amount) * max(abs(wave.amplitude.x), abs(wave.amplitude.y)) * side
            return Self.centered(.wave, wave, at: center, reach: reach)
        case .waveEquation: return .unchanged
        case .twirl(let angle, let radius, let falloff, let arms, let armOffset, let center):
            let record = TwirlParameters(angle: Float(angle.radians) * scale, radius: Float(max(0, radius)), falloff: Float(falloff), arms: arms, armOffset: Float(armOffset.radians))
            return Self.centered(.twirl, record, at: center, reach: SIMD2(repeating: min(diagonal, 2 * record.radius * side)))
        case .bulge(let amount, let axes, let radius, let center):
            let record = BulgeParameters(amount: Float(amount) * scale, axes: axes, radius: Float(max(0, radius)))
            return Self.centered(.bulge, record, at: center, reach: SIMD2(repeating: min(diagonal, abs(record.amount) * record.radius * side)))
        case .kaleidoscope(let mirrors, let rotation, let zoom, let center):
            let record = KaleidoscopeParameters(count: max(1, mirrors), rotation: Float(rotation.radians), zoom: Float(max(0.01, zoom)))
            return Self.centered(.kaleidoscope, record, at: center, reach: extent)
        case .polar(let conversion, let center, let feather):
            let record = SIMD3(Self.vector(center), Float(feather.degrees / 360))
            return Self.drawn(conversion == .rectangularToPolar ? .polarInverse : .polar, record, reach: extent)
        case .panorama(let output, let input, let heading, let elevation, let roll):
            return switch (input.layout(extent: extent), output.layout(extent: extent)) {
            case (let source?, let destination?):
                {
                    let turn =
                        simd_quatf(angle: Float(roll.radians), axis: SIMD3(0, 0, 1)) * simd_quatf(angle: Float(elevation.radians), axis: SIMD3(1, 0, 0))
                        * simd_quatf(angle: Float(-heading.radians), axis: SIMD3(0, 1, 0))
                    let record = PanoramaRecord(output: destination, input: source, turn: turn.inverse.vector)
                    return Self.drawn(source.kind == .equirectangular ? .panoramaPeriodic : .panorama, record, reach: extent)
                }()
            case (nil, _), (_, nil): .unchanged
            }
        case .affine(let transform):
            let matrix = simd_float3x3(
                columns: (SIMD3(Float(transform.a), Float(transform.b), 0), SIMD3(Float(transform.c), Float(transform.d), 0), SIMD3(Float(transform.tx), Float(transform.ty), 1)))
            return Self.planar(matrix, extent: extent)
        case .cornerPin(let topLeft, let topRight, let bottomRight, let bottomLeft, let inverse):
            return Self.homography(Self.vector(topLeft), Self.vector(topRight), Self.vector(bottomRight), Self.vector(bottomLeft)).map { Self.planar(inverse ? $0 : $0.inverse, extent: extent) }
                ?? .unchanged
        case .cameraShake(let travel, let turn, let sway, let tremor, let tremorMix, let coupling, let zoom, let octaves, let seed):
            let gain = Float(turn.radians) * scale
            let pose = PoseShakeParameters(
                rate: tremor, sway: sway, tremor: min(max(0, tremorMix), 1), coupling: min(max(0, coupling), 1), amplitude: travel * scale, rotation: gain, zoom: max(zoom, 0.01),
                octaves: octaves.layout, seed: Self.seed(seed, stream: SeedStream.cameraShake.rawValue))
            let expansion = 0.5 * diagonal * (min(2, abs(gain)) + max(pose.zoom, 1 / pose.zoom) - 1)
            return Self.drawn(.shake, Float(context.time), reach: simd_abs(travel) * (scale * side) + expansion, payload: Data(elements: [pose]))
        case .parametricDisplacement(let strength, let map):
            let record = DisplacementRecord(map: (map ?? .whole).record(at: context.time), strength: Float(strength) * scale, photographic: map == nil ? 1 : 0)
            return Self.drawn(.displacement, record, reach: SIMD2(repeating: max(pixel, abs(record.strength))), image: map?.picture?.image)
        case .lensWarp(let k1, let k2, let p1, let p2, let k3, let zoom, let fit, let direction):
            let fold = Self.lensFold(k1: Double(k1), k2: Double(k2), k3: Double(k3))
            let lens = LensDistortionParameters(k1: Float(k1), k2: Float(k2), p1: Float(p1), p2: Float(p2), k3: Float(k3), fold: fold)
            let window = Self.lensWindow(extent: extent, lens: lens, direction: direction, zoom: Float(max(0.01, zoom)), fit: Float(min(max(0, fit), 1)))
            let record = LensWarpRecord(lens: lens, center: window.center, scale: window.scale, inverse: direction == .correct ? 1 : 0)
            return Self.drawn(.lens, record, reach: extent)
        case .projectionReproject(let tiltX, let tiltY, let zoom):
            let tilt = SIMD2(Float(tiltX), Float(tiltY))
            let bounds = max(1, (abs(tilt.x) + abs(tilt.y)) / 1.6)
            let gradient = tilt / bounds * Float(max(0.25, zoom))
            let origin = Float(max(0.25, zoom)) - 0.5 * (gradient.x + gradient.y)
            let x = SIMD3<Float>(1 + 0.5 * gradient.x, 0.5 * gradient.x, gradient.x)
            let y = SIMD3<Float>(0.5 * gradient.y, 1 + 0.5 * gradient.y, gradient.y)
            let translation = (origin - 1) * SIMD2<Float>(repeating: 0.5)
            return Self.planar(simd_float3x3(columns: (x, y, SIMD3(translation.x, translation.y, origin))), extent: extent)
        case .curvedEdgeScroll(let edgeBand, let curlPixels, let pinch):
            let record = EdgeCurlRecord(band: Float(min(max(edgeBand, .leastNormalMagnitude), 0.5)), curl: Float(curlPixels) * scale, pinch: Float(pinch) * scale)
            return Self.drawn(.edgeCurl, record, reach: SIMD2(extent.x * 0.5 * abs(record.pinch), abs(record.curl)))
        case .embossRelief(let strength, let angle, let grayMix):
            let record = EmbossRecord(facing: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), strength: Float(strength), gray: Float(min(max(grayMix, 0), 1)))
            return Self.drawn(.emboss, record, reach: SIMD2(repeating: pixel))
        case .pixelSort(let lowThreshold, let highThreshold, let spanLength, let axis, let descending, let jitter, let seed, let metric)
        where pixel.isFinite && pixel > 0 && jitter.isFinite && (spanLength.map { $0.isFinite && $0 > 0 } ?? true):
            let vertical = axis == .vertical
            let record = Self.sortRecord(
                low: lowThreshold, high: highThreshold, spanLength: spanLength, vertical: vertical, descending: descending, jitter: jitter, seed: seed, metric: metric, scale: scale, pixel: pixel)
            let reach: SIMD2<Float> =
                switch record.span {
                case 0: vertical ? SIMD2(0, extent.y) : SIMD2(extent.x, 0)
                case let pitch: (vertical ? SIMD2(0, 1) : SIMD2(1, 0)) * (Float(pitch) * (1 + record.jitter) + 1) * pixel
                }
            return Self.drawn(.pixelSort, record, reach: reach)
        case .pixelSort: return .unchanged
        case .liquify(let center, let radius, let strength, let mode, let falloff, let pressure, let turn):
            let pointer = context.interaction
            let location = pointer.isActive ? SIMD2(Float(pointer.normalizedLocation.x), Float(pointer.normalizedLocation.y)) : Self.vector(center)
            let gain = Float(strength) * scale
            let translation = SIMD2(Float(pointer.velocity.dx), Float(pointer.velocity.dy)) * (Float(pressure) * gain)
            let reach = Float(max(CGFloat(pixel), radius))
            let record = LiquifyRecord(
                center: location, travel: mode == .push ? translation : .zero, radius: reach, pressure: mode == .pinch ? -gain : 0, turn: mode == .twirl ? -Float(turn.radians) * gain : 0,
                falloff: Float(max(1, falloff)))
            let expansion = min(diagonal, abs(1 - exp2(record.pressure)) * reach + min(2, abs(record.turn)) * reach)
            return Self.drawn(.liquify, record, reach: simd_abs(record.travel) + expansion)
        case .meshDeform(let offset, let bulge, let twist):
            let limit = 1 - CGFloat.ulpOfOne
            let radial = Float(min(max(bulge, -limit), limit / 2)) * scale
            let record = MeshWarpRecord(offset: SIMD2(Float(offset.width), Float(offset.height)), bulge: radial, twist: Float(twist.radians) * scale)
            let expansion = (abs(record.bulge) + min(2, abs(record.twist))) * side * 0.5
            return Self.drawn(.mesh, record, reach: simd_abs(record.offset) * extent + expansion)
        }
    }

    // --- [LENS]

    private static func lensFold(k1: Double, k2: Double, k3: Double) -> Float {
        let a = 7 * k3
        let b = 5 * k2
        let c = 3 * k1
        let d = 1.0
        let polish: (Double) -> Double = { initial in
            (0..<4).reduce(initial) { value, _ in
                let evaluated = ((a * value + b) * value + c) * value + d
                let slope = (3 * a * value + 2 * b) * value + c
                return slope.isFinite && abs(slope) > 1e-18 ? value - evaluated / slope : value
            }
        }
        let candidates: [Double] =
            switch (abs(a) <= 1e-15, abs(b) <= 1e-15) {
            case (true, true): c < 0 ? [-d / c] : []
            case (true, false):
                {
                    let discriminant = c * c - 4 * b * d
                    let root = discriminant.squareRoot()
                    let q = -0.5 * (c + copysign(root, c))
                    return discriminant < 0 ? [] : q == 0 ? [(-c + root) / (2 * b), (-c - root) / (2 * b)] : [q / b, d / q]
                }()
            case (false, _):
                {
                    let b1 = b / a
                    let c1 = c / a
                    let d1 = d / a
                    let shift = b1 / 3
                    let p = c1 - b1 * b1 / 3
                    let q = (2 * b1 * b1 * b1) / 27 - (b1 * c1) / 3 + d1
                    let discriminant = 0.25 * q * q + (p * p * p) / 27
                    return if discriminant > 1e-18 {
                        {
                            let root = discriminant.squareRoot()
                            return [cbrt(-0.5 * q + root) + cbrt(-0.5 * q - root) - shift]
                        }()
                    } else if abs(p) <= 1e-15 { [-cbrt(q) - shift] } else if discriminant >= -1e-18 { [3 * q / p - shift, -1.5 * q / p - shift] } else {
                        {
                            let radius = 2 * (-p / 3).squareRoot()
                            let angle = acos(min(max(3 * q / (p * radius), -1), 1)) / 3
                            return (0..<3).map { index in radius * cos(angle - 2 * .pi * Double(index) / 3) - shift }
                        }()
                    }
                }()
            }
        func positive(_ root: Double) -> Bool { root.isFinite && root > 0 }
        let roots: [Double] = candidates.filter(positive).map(polish)
        return roots.filter(positive).min().map(Float.init) ?? .infinity
    }

    private static func distortPoint(_ point: SIMD2<Double>, lens: LensDistortionParameters) -> SIMD2<Double>? {
        let squared = simd_length_squared(point)
        let scale = 1 + squared * (Double(lens.k1) + squared * (Double(lens.k2) + squared * Double(lens.k3)))
        let tangential = SIMD2(Double(lens.p2), Double(lens.p1))
        let moved = point * (scale + 2 * simd_dot(point, tangential)) + squared * tangential
        return squared <= Double(lens.fold) && moved.x.isFinite && moved.y.isFinite ? moved : nil
    }

    private static func undistortPoint(_ point: SIMD2<Double>, lens: LensDistortionParameters) -> SIMD2<Double>? {
        let tangential = SIMD2(Double(lens.p2), Double(lens.p1))
        let reach = simd_length(point)
        let tolerance = 1e-9 * max(1, reach)
        let radial: (Double) -> (scale: Double, slope: Double) = { squared in
            let inner = Double(lens.k1) + squared * (Double(lens.k2) + squared * Double(lens.k3))
            let slope = Double(lens.k1) + squared * (2 * Double(lens.k2) + 3 * squared * Double(lens.k3))
            return (1 + squared * inner, slope)
        }
        let radialError: (Double) -> (excess: Double, rate: Double) = { radius in
            let squared = radius * radius
            let pair = radial(squared)
            return (radius * pair.scale - reach, pair.scale + 2 * squared * pair.slope)
        }
        let bounded = lens.fold.isFinite
        let solve: () -> SIMD2<Double>? = {
            let initialUpper = bounded ? Double(lens.fold).squareRoot() : max(reach, .leastNormalMagnitude)
            let upper = bounded ? initialUpper : (0..<63).reduce(initialUpper) { current, _ in radialError(current).excess < 0 ? current * 2 : current }
            let converged: () -> SIMD2<Double>? = {
                let radius = (0..<63).reduce((value: min(reach, upper), low: 0.0, high: upper)) { state, _ in
                    let (excess, rate) = radialError(state.value)
                    let low = excess < 0 ? state.value : state.low
                    let high = excess > 0 ? state.value : state.high
                    let middle = 0.5 * (low + high)
                    let newton = rate > 0 ? state.value - excess / rate : middle
                    let next = newton >= low && newton <= high ? newton : middle
                    return abs(excess) <= tolerance ? state : (next, low, high)
                }.value
                let seed = reach > 0 ? point * (radius / reach) : .zero
                let solveTangential: () -> SIMD2<Double>? = {
                    let solved = (0..<32).reduce(seed) { guess, _ in
                        let squared = simd_length_squared(guess)
                        let (scale, slope) = radial(squared)
                        let residual = guess * (scale + 2 * simd_dot(guess, tangential)) + squared * tangential - point
                        let diagonal = scale + 2 * simd_dot(guess, tangential) + guess * (2 * slope * guess + 4 * tangential)
                        let mixed = 2 * (slope * guess.x * guess.y + guess.x * tangential.y + guess.y * tangential.x)
                        let determinant = diagonal.x * diagonal.y - mixed * mixed
                        let next = guess - (SIMD2(diagonal.y, diagonal.x) * residual - mixed * SIMD2(residual.y, residual.x)) / determinant
                        return simd_length(residual) > tolerance && determinant != 0 && determinant.isFinite && next.x.isFinite && next.y.isFinite ? next : guess
                    }
                    return distortPoint(solved, lens: lens).flatMap { check in simd_distance(check, point) <= 1e-4 * max(1, reach) ? solved : nil }
                }
                return tangential == .zero ? (abs(radialError(radius).excess) <= 1e-5 * max(1, reach) ? seed : nil) : solveTangential()
            }
            return radialError(upper).excess >= 0 ? converged() : nil
        }
        return reach.isFinite ? solve() : nil
    }

    private static func lensWindow(extent: SIMD2<Float>, lens: LensDistortionParameters, direction: LensDirection, zoom: Float, fit: Float) -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
        let baseScale = SIMD2<Float>(repeating: 1 / zoom)
        let validInput = fit > 0 && extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0
        let fitted: () -> (center: SIMD2<Float>, scale: SIMD2<Float>) = {
            let diagonal = Double(simd_length(extent))
            let ax = Double(extent.x) / diagonal
            let ay = Double(extent.y) / diagonal
            let samples = 32
            let fractions = (0...samples).map { index in 2 * Double(index) / Double(samples) - 1 }
            let map: (SIMD2<Double>) -> SIMD2<Double>? = direction == .distort ? { undistortPoint($0, lens: lens) } : { distortPoint($0, lens: lens) }
            let left = fractions.compactMap { t in map(SIMD2(-ax, t * ay))?.x }
            let right = fractions.compactMap { t in map(SIMD2(ax, t * ay))?.x }
            let top = fractions.compactMap { t in map(SIMD2(t * ax, -ay))?.y }
            let bottom = fractions.compactMap { t in map(SIMD2(t * ax, ay))?.y }
            let count = samples + 1
            let complete = left.count == count && right.count == count && top.count == count && bottom.count == count
            return switch (complete, left.max(), right.min(), top.max(), bottom.min()) {
            case (true, let lowX?, let highX?, let lowY?, let highY?) where highX > lowX && highY > lowY:
                {
                    let fittedCenter = SIMD2(0.5 * (lowX + highX), 0.5 * (lowY + highY))
                    let fittedScale = min((highX - lowX) / (2 * ax), (highY - lowY) / (2 * ay))
                    let corners = [SIMD2(-ax, -ay), SIMD2(ax, -ay), SIMD2(ax, ay), SIMD2(-ax, ay)]
                    let validCorners = direction == .correct || corners.allSatisfy { corner in simd_length_squared(fittedCenter + corner * fittedScale) <= Double(lens.fold) }
                    let center = SIMD2<Float>(Float(fittedCenter.x), Float(fittedCenter.y)) * fit
                    let scale = (1 + (Float(fittedScale) - 1) * fit) / zoom
                    return fittedScale.isFinite && fittedScale > 0 && validCorners ? (center, SIMD2(repeating: scale)) : (.zero, baseScale)
                }()
            default: (.zero, baseScale)
            }
        }
        return validInput ? fitted() : (.zero, baseScale)
    }

    // --- [COORDINATES]

    private static func sortRecord(
        low: CGFloat, high: CGFloat, spanLength: CGFloat?, vertical: Bool, descending: Bool, jitter: CGFloat, seed: Int32, metric: SortMetric, scale: Float, pixel: Float
    ) -> PixelSortRecord {
        let clampedJitter = Float(min(max(0, jitter), 1))
        let span: UInt32 = spanLength.map { length in UInt32(max(1, (Float(length) * scale / pixel).rounded(.up))) } ?? 0
        return PixelSortRecord(
            seed: Self.seed(seed, stream: 0), vertical: vertical ? 1 : 0, low: Float(low), high: Float(high), jitter: clampedJitter, span: span, descending: descending ? 1 : 0, metric: metric)
    }

    private static func seed(_ value: Int32, stream: UInt32) -> SeedParameters { SeedParameters(seed: value, period: 0, stream: stream) }

    private static func vector(_ point: UnitPoint) -> SIMD2<Float> { SIMD2(Float(point.x), Float(point.y)) }

    private static func drawn(_ function: WarpFunction, _ record: some BitwiseCopyable, reach: SIMD2<Float>, image: Image? = nil, payload: Data = Data()) -> EffectDraw {
        EffectDraw(function, record, payload: payload, image: image, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }

    private static func centered(_ function: WarpFunction, _ field: some BitwiseCopyable, at center: UnitPoint, reach: SIMD2<Float>) -> EffectDraw {
        drawn(function, vector(center), reach: reach, payload: Data(elements: [field]))
    }

    private static func planar(_ matrix: simd_float3x3, extent: SIMD2<Float>) -> EffectDraw {
        let (x, y, z) = matrix.columns
        let record = PackedFloat4x4(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
        let corners = [SIMD2<Float>.zero, SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let bounds = corners.reduce((nearest: Float.infinity, reach: SIMD2<Float>.zero)) { bounds, corner in
            let point = matrix * SIMD3(corner.x, corner.y, 1)
            let offset = SIMD2(point.x, point.y) - point.z * corner
            return (min(bounds.nearest, point.z), simd_max(bounds.reach, simd_abs(offset)))
        }
        let remainder = simd_abs(SIMD2(x.z, y.z)) * 0.25
        let reach = bounds.nearest > 0 ? extent * simd_min(.one, (bounds.reach + remainder) / bounds.nearest) : extent
        return drawn(.planar, record, reach: reach)
    }

    private static func homography(_ topLeft: SIMD2<Float>, _ topRight: SIMD2<Float>, _ bottomRight: SIMD2<Float>, _ bottomLeft: SIMD2<Float>) -> simd_float3x3? {
        let right = topRight - bottomRight
        let bottom = bottomLeft - bottomRight
        let edges = simd_float2x2(columns: (right, bottom))
        let perspective = edges.inverse * (topLeft - topRight + bottomRight - bottomLeft)
        let depths = SIMD2<Float>.one + perspective
        let horizontal = topRight * depths.x - topLeft
        let vertical = bottomLeft * depths.y - topLeft
        let matrix = simd_float3x3(columns: (SIMD3(horizontal.x, horizontal.y, perspective.x), SIMD3(vertical.x, vertical.y, perspective.y), SIMD3(topLeft.x, topLeft.y, 1)))
        let determinant = matrix.determinant
        return determinant.isFinite && determinant > 0 && depths.x > 0 && depths.y > 0 && 1 + perspective.x + perspective.y > 0 ? matrix : nil
    }

    private static func active(_ waves: [RippleWave], scale: Float, time: Double) -> [RippleWaveRecord] {
        let live = waves.filter { $0.lifetime?.contains(time) == true }
        return live.max(count: Self.rippleCapacity) { lhs, rhs in lhs.start < rhs.start }.map { wave in
            let elapsed = time - wave.start
            let attenuation = Float(exp(-elapsed * wave.damping))
            let crest = wave.crest ?? min(1, abs(wave.amplitude) * scale / 32)
            return RippleWaveRecord(
                origin: wave.origin, elapsed: Float(elapsed), crest: crest * attenuation, amplitude: wave.amplitude * scale * attenuation, frequency: wave.frequency, speed: wave.speed,
                decay: wave.decay)
        }
    }
}

extension RippleRecord {
    fileprivate init(_ waves: [RippleWaveRecord]) {
        let still = RippleWaveRecord()
        let held: (Int) -> RippleWaveRecord = { index in index < waves.count ? waves[index] : still }
        self.init(waves: (held(0), held(1), held(2), held(3), held(4), held(5), held(6), held(7)), count: UInt32(waves.count))
    }
}
