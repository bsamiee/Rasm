internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

internal enum OpticsFunction: String, EffectFunction {
    case bokeh = "bokeh_blur"
    case kuwahara
    case sharpen
    case guided = "nearby_guided"
    case diffraction

    var usage: Shader.UsageType { .layerEffect }
}

public struct Aperture: Hashable, Sendable {
    public let blades: Int
    public let rotation: Angle
    public let roundness: CGFloat
    public let obstruction: CGFloat
    public let squeeze: CGFloat

    public init(blades: Int = 7, rotation: Angle = .zero, roundness: CGFloat = 0.35, obstruction: CGFloat = 0, squeeze: CGFloat = 1) {
        self.blades = min(max(3, blades), 64)
        self.rotation = rotation
        self.roundness = CGFloat(transitionProgress(roundness))
        self.obstruction = CGFloat(min(0.99, transitionProgress(obstruction)))
        self.squeeze = min(max(squeeze, 0.125), 8)
    }

    private var circumradius: Double {
        let count = Double(blades)
        let round = Double(roundness)
        let arc = 2 * asin(round * sin(.pi / count))
        let segment = round == 0 ? 0 : (arc - sin(arc)) / (round * round)
        return sqrt((2 * .pi) / (count * (sin(2 * .pi / count) + segment)))
    }

    internal var record: IrisParameters {
        IrisParameters(
            blades: Int32(blades), rotation: Float(rotation.radians), roundness: Float(roundness), obstruction: Float(obstruction), squeeze: Float(squeeze), circumradius: Float(circumradius))
    }
}

public enum OpticsEffect: Sendable {
    public enum ChromaticMode: CaseIterable, Sendable {
        case radial
        case directional
    }

    public enum Velocity: Equatable, Sendable {
        case authored(CGVector)
        case drag
    }

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct BokehDoF: DrawnEffect {
        public var circleOfConfusion: Varying = 0.006
        public var aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 1)
        public var fringe: CGFloat = 0
        public var highlightBoost: CGFloat = 0
        public var catEye: CGFloat = 0
        public var swirl: Angle = .zero
        public var spherical: CGFloat = 0

        private var pupil: LensPupil {
            LensPupil(
                iris: aperture.record, axialColor: Float(min(max(fringe, -0.5), 0.5)), spherical: Float(min(max(spherical, -0.3), 1)), barrel: Float(min(max(0, catEye), 1)),
                swirl: Float(swirl.radians))
        }

        public var drivers: EffectDriver { circleOfConfusion.follows?.drivers ?? [] }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = BokehBlur(
                radius: circleOfConfusion.record(at: context.time, scale: size.shortSide), pupil: pupil, highlights: Float(min(max(0, highlightBoost), 16)),
                taps: Float(min(budget.maxBlurTaps + 5, 256)))
            return EffectDraw(OpticsFunction.bokeh, record, images: [circleOfConfusion.follows?.picture(in: size)?.image], reach: .square(abs(record.radius.value) * record.pupil.iris.maximumRadius))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let (record, maximum) = try OpticsEffect.radius(circleOfConfusion, source: source, image: image, context: context)
            let settings = DefocusGather(
                pupil: pupil, channelScale: SIMD4(repeating: 1), limit: maximum, highlights: Float(min(max(0, highlightBoost), 16)), depth: .init(), border: .clamp, reserved: 0)
            try EffectLibrary.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let coverage = try OpticsEffect.radii(like: source, session: session, in: graph)
                let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
                let frame = EffectFrame(pixel: Float(context.pixelLength), encoding: encoding, size: Int32(MemoryLayout<VaryingUniforms>.size))
                let radii = EffectLibrary.pass("bokeh_radius", textures: [coverage, source, image], buffers: [.value(frame), .value(record)])
                let levels = try DefocusLevels(settings, width: input.width, height: input.height, isUniform: record.coverage.kind == .constant) { descriptor throws(RenderingError) in
                    try graph.texture(descriptor, label: "Bokeh.Level")
                }
                return try [radii] + ImageOptics.defocus(input, radius: coverage, settings: settings, into: output, signedRadii: false, levels: levels)
            }
        }
    }

    @MemberwiseInit(.public) public struct VelocityMotionBlur: SurfaceBlurEffect {
        public var source: Velocity = .authored(CGVector(dx: 0.04, dy: 0))
        public var shutter: Double = 0.5
        public var taper: CGFloat = 0.5

        public var drivers: EffectDriver { source == .drag ? .drag : [] }

        private func record(shortSide: Double, context: EffectContext, budget: EffectBudget) -> DirectionalBlur {
            let velocity: SIMD2<Float> =
                switch source {
                case .authored(let velocity): SIMD2(Float(velocity.dx), Float(velocity.dy)) * Float(shortSide)
                case .drag: SIMD2(Float(context.interaction.velocity.dx), Float(context.interaction.velocity.dy))
                }
            return DirectionalBlur(
                travel: velocity * (Float(min(max(shutter, 0), 2)) * 0.5), center: SIMD2(repeating: 0.5), zoom: 0, spin: 0, order: 1, roundness: 1, taper: Float(min(max(0, taper), 1)), dispersion: 0,
                taps: Float(max(1, budget.maxBlurTaps)), edge: .clamp)
        }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(shortSide: size.shortSide, context: context, budget: budget)
            return EffectDraw(BlurFunction.directional, record, reach: CGSize(width: CGFloat(abs(record.travel.x)), height: CGFloat(abs(record.travel.y))))
        }

        public func recipe(in size: CGSize, context: EffectContext, budget: EffectBudget) -> BlurEffect.Recipe {
            let record = record(shortSide: size.shortSide, context: context, budget: budget)
            return .init(passes: record.travel == .zero ? .copy : .single(.init(.directional, record)), scalars: [record.travel.x, record.travel.y])
        }
    }

    @MemberwiseInit(.public) public struct AnisotropicKuwahara: DrawnEffect {
        public var radius: Varying = Varying(14.0 / 1080)
        public var uniformity: CGFloat = 10 / 1080
        public var sharpness: CGFloat = 8
        public var eccentricity: CGFloat = 1

        public var drivers: EffectDriver { radius.follows?.drivers ?? [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = Kuwahara(radius: radius.record(at: context.time, scale: size.shortSide), sharpness: Float(min(max(sharpness, 1), 16)), eccentricity: Float(min(max(0, eccentricity), 2)))
            let support = abs(record.radius.value) * (1 + record.eccentricity)
            return EffectDraw(OpticsFunction.kuwahara, record, images: [radius.follows?.picture(in: size)?.image], reach: .square(max(support, 1.5)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let (record, maximum) = try OpticsEffect.radius(radius, source: source, image: image, context: context)
            try EffectLibrary.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let follows = record.coverage.kind == .constant ? nil : radius.follows
                let field = try follows.map { authored throws(RenderingError) in
                    let coverage = try OpticsEffect.radii(like: source, session: session, in: graph)
                    let working = context.withTime(context.time, destination: context.destination.stored(in: source.pixelFormat))
                    try authored.draw(in: working.size(of: coverage), context: working, budget: budget).encode(source: source, destination: coverage, context: working, into: &graph, image: image)
                    return coverage
                }
                let constant = record.coverage.inverted != 0 ? 1 - record.coverage.shape.x : record.coverage.shape.x
                let fixed = abs(record.least + (1 - record.least) * min(max(0, constant), 1))
                return try ImageKuwahara.sectors(
                    radius: field == nil ? maximum * fixed : maximum, uniformity: Float(max(0, uniformity) * Double(min(source.width, source.height)) / 3),
                    sharpness: Float(min(max(sharpness, 1), 16)), eccentricity: Float(min(max(0, eccentricity), 2)), coverage: field, least: record.least
                ).passes(from: input, into: output)
            }
        }
    }

    @MemberwiseInit(.public) public struct AdaptiveSharpen: DrawnEffect {
        public var strength: CGFloat = 0.5
        public var radius: CGFloat = 1 / 1080
        public var contrast: ClosedRange<Float>? = 0.2...0.85

        private func parameters(in size: CGSize) -> AdaptiveSharpenParameters {
            let luminance = Gamut.sRGB.luminanceWeights
            return AdaptiveSharpenParameters(
                luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), amount: Float(min(max(strength, 0), 2)), radius: Float(max(radius, 0) * size.shortSide),
                onset: max(0, contrast?.lowerBound ?? .greatestFiniteMagnitude), ceiling: max(0, contrast?.upperBound ?? .greatestFiniteMagnitude))
        }

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = parameters(in: size)
            return EffectDraw(OpticsFunction.sharpen, record, reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let pixels = CGSize(width: source.width, height: source.height)
            let record = parameters(in: pixels)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                [Pass("adaptive_sharpen", bindings: Pass.bindings([output, input], buffers: [.value(record)]), library: .rendering)]
            }
        }
    }

    @MemberwiseInit(.public) public struct Bilateral: DrawnEffect {
        public var sigma: CGFloat = 0.14
        public var radius: CGFloat = 3
        public var downsample: Int = 1

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let luminance = Gamut.sRGB.luminanceWeights
            let deviation = Float(max(0.02, sigma))
            let record = NearbyGuidedParameters(luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), radius: Float(max(radius, 0)), tolerance: deviation * deviation)
            return EffectDraw(OpticsFunction.guided, record, reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let guided = ImageGuidedFilter(radius: max(1, Int((radius / context.pixelLength).rounded())), tolerance: Float(max(0.02, sigma)), downsample: max(1, downsample))
            try EffectLibrary.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try guided.passes(from: input, guide: image, into: output)
            }
        }
    }

    @MemberwiseInit(.public) public struct DiffractionPSF: DrawnEffect {
        public var radius: CGFloat = 32 / 1080
        public var aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 0)
        public var threshold: CGFloat = 0
        public var intensity: CGFloat = 1
        public var spectralSpread: Double = 1
        public var core: CGFloat = 2 / 1080

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let shortSide = size.shortSide
            let sides = min(max(aperture.blades, 3), 12)
            let rays = sides.isMultiple(of: 2) ? sides : 2 * sides
            let reach = Double(max(0, radius)) * shortSide
            let count = Int(min(Double(budget.maxBlurTaps), ceil(reach / (2 * context.pixelLength))))
            let step = reach / Double(max(1, count))
            let width = max(Double(core) * shortSide, context.pixelLength)
            let strength = Float(max(0, intensity)) / Float(rays)
            let wedges = (0..<sides).map { edge in
                let turn = Double(edge) * 2 * .pi / Double(sides)
                return SIMD2(cos(turn), sin(turn) * tan(.pi / Double(sides)))
            }
            func power(_ frequency: Double) -> Float {
                let amplitude = wedges.reduce(SIMD2<Double>.zero) { sum, edge in
                    let phase = frequency * edge.x
                    let sweep = frequency * edge.y
                    let slit = sweep == 0 ? 1 : sin(sweep) / sweep
                    return sum + SIMD2(cos(phase), sin(phase)) * (edge.x * slit)
                }
                let normalized = amplitude * (2 / (frequency * Double(sides)))
                return Float((normalized * normalized).sum())
            }
            let spectrum = SIMD3(656.28, 546.07, 486.13)
            let scale = SIMD3<Double>(repeating: 1) + (spectrum / spectrum.y - 1) * min(max(0, spectralSpread), 1)
            let profile = (0..<count).map { index in
                let distance = (Double(index) + 0.5) * step
                let frequency = SIMD3(repeating: .pi * distance / width) / scale
                return SIMD3(power(frequency.x), power(frequency.y), power(frequency.z))
            }
            let total = profile.reduce(SIMD3<Float>(repeating: .leastNormalMagnitude), +)
            let samples = profile.enumerated().map { index, energy in SIMD4(energy / total * strength, Float((Double(index) + 0.5) * step)) }
            let axes = (0..<rays).map { index in
                let angle = aperture.rotation.radians + Double(index) * 2 * .pi / Double(rays)
                return SIMD4(Float(cos(angle)), Float(sin(angle)), 0, 0)
            }
            let record = Diffraction(rays: UInt32(rays), taps: UInt32(count), threshold: Float(max(0, threshold)))
            return EffectDraw(OpticsFunction.diffraction, record, payload: Data(elements: samples + axes), reach: .square(Float(reach)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try EffectLibrary.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let shortPixels = Double(min(source.width, source.height))
                let isDisplayP3 = context.destination.stored(in: source.pixelFormat).linear.displayEncoding == .linearDisplayP3
                return try OpticsEffect.diffract(
                    input, into: output, radius: radius * CGFloat(shortPixels), aperture: aperture, threshold: Float(max(0, threshold)), intensity: Float(max(0, intensity)),
                    spectralSpread: min(max(0, spectralSpread), 1), core: max(Double(core) * shortPixels, 1), displayP3: isDisplayP3, session: session, graph: &graph)
            }
        }
    }

    @MemberwiseInit(.public) public struct ChromaticFringe: SurfaceBlurEffect {
        public var separation: CGFloat = 4
        public var angle: Angle = .zero
        public var mode: ChromaticMode = .radial
        public var order: CGFloat = 2
        public var center: UnitPoint = .center

        private func record(in budget: EffectBudget) -> DirectionalBlur {
            let length = Float(separation).isFinite ? Float(separation) : 0
            return DirectionalBlur(
                travel: mode == .radial ? .zero : length * angle.direction, center: SIMD2(Float(center.x), Float(center.y)), zoom: mode == .radial ? length : 0, spin: 0,
                order: Float(min(max(0, order), 8)), roundness: 0, taper: 0, dispersion: 1, taps: Float(max(1, budget.maxBlurTaps)), edge: .clamp)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(in: budget)
            return EffectDraw(BlurFunction.directional, record, reach: CGSize(width: CGFloat(abs(record.travel.x) + abs(record.zoom)), height: CGFloat(abs(record.travel.y) + abs(record.zoom))))
        }

        public func recipe(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> BlurEffect.Recipe {
            let record = record(in: budget)
            return .init(passes: record.travel == .zero && record.zoom == 0 ? .copy : .single(.init(.directional, record)), scalars: [record.travel.x, record.travel.y, record.zoom])
        }
    }

    // --- [ENCODING]

    private static func radius(_ radius: Varying, source: any MTLTexture, image: (any MTLTexture)?, context: EffectContext) throws(RenderingError) -> (record: VaryingUniforms, maximum: Float) {
        let pixel = Float(context.pixelLength)
        let record = radius.record(at: context.time, scale: Double(min(source.width, source.height)) * Double(pixel))
        let maximum = abs(record.value) / pixel
        try RenderingError.require(maximum.isFinite && maximum < Float(source.device.maximumTexture2DExtent), .parameters)
        try RenderingError.require(radius.follows?.readsPicture != true || image != nil, .requiredInput)
        return (record, maximum)
    }

    private static func radii(like source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
        try session.resources(of: VaryingUniforms.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .r32Float, label: "Optics.Radius")
        }
    }

    fileprivate static func diffract(
        _ source: any MTLTexture, into destination: any MTLTexture, radius: CGFloat, aperture: Aperture, threshold: Float, intensity: Float, spectralSpread: Double, core: Double, displayP3: Bool,
        session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        switch (radius.isFinite && radius >= 1, intensity > 0) {
        case (true, true):
            let tile = FourierTiles.side
            let lines = FourierTiles.linesPerGroup
            let halfPSF = Int(min(ceil(radius), CGFloat(tile / 4 - 1)))
            let psfSide = 2 * halfPSF + 1
            let step = tile - 2 * halfPSF
            let tilesX = 1 + (source.width - 1) / step
            let tilesY = 1 + (source.height - 1) / step
            let group = MTLSize(width: tile / FourierTiles.samplesPerLane, height: lines, depth: 1)
            func grid(rows: Int, slices: Int = 1) -> Pass.Grid { .threadgroups(MTLSize(width: 1, height: 1 + (rows - 1) / lines, depth: slices), threadsPerThreadgroup: group) }

            let spectrum = try session.resources(of: Diffraction.self, for: (aperture, halfPSF, core.bitPattern, spectralSpread.bitPattern, displayP3), in: graph) { allocator throws(RenderingError) in
                let texture = try allocator.texture(width: tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Spectrum", slices: 2)
                return (texture: texture, submitted: OSAllocatedUnfairLock(initialState: false))
            }
            graph.residency.retain(spectrum.texture)
            switch spectrum.submitted.withLock({ $0 }) {
            case true: ()
            case false:
                let markSubmitted: @Sendable () -> Void = { spectrum.submitted.withLock { $0 = true } }
                try graph.prepare(spectrum.texture, onSubmission: markSubmitted) { graph throws(RenderingError) in
                    let spatial = try session.makeTexture(width: psfSide, height: psfSide, pixelFormat: .rgba32Float, label: "Diffraction.Spatial")
                    let rows = try session.makeTexture(width: tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.SpreadRows", slices: 2)
                    let star = DiffractionSpread(
                        block: SpreadBlock(width: Int32(psfSide), height: Int32(psfSide), left: 0, top: 0), iris: aperture.record, radius: Float(core), dispersion: Float(spectralSpread),
                        gamut: displayP3 ? display_p3_gamut : rec709_gamut)
                    let spread = [
                        Pass("diffraction_spread", bindings: Pass.bindings([spatial], buffers: [.value(star)]), library: .rendering),
                        Pass("fourier_spread_rows", bindings: Pass.bindings([rows, spatial]), library: .rendering, grid: grid(rows: tile, slices: rows.arrayLength)),
                        Pass("fourier_spread_columns", bindings: Pass.bindings([spectrum.texture, rows]), library: .rendering, grid: grid(rows: tile, slices: spectrum.texture.arrayLength))
                    ]
                    try EffectLibrary.encode(spread, into: &graph)
                }
            }

            let pairs = (tilesX * tilesY + 1) / 2
            let capacity = min(pairs, session.device.maximumTexture2DExtent / tile)
            let atlas = try session.resources(of: OpticsFunction.self, for: capacity, in: graph) { allocator throws(RenderingError) in
                let forward = try allocator.texture(width: capacity * tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Forward", slices: 2)
                let inverse = try allocator.texture(width: capacity * tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Inverse", slices: 2)
                return (forward: forward, inverse: inverse)
            }
            graph.residency.retain(atlas.forward)
            graph.residency.retain(atlas.inverse)
            return stride(from: 0, to: pairs, by: capacity).flatMap { first -> [Pass] in
                let width = min(capacity, pairs - first)
                let layout = FourierTiles(first: UInt32(2 * first), support: UInt32(halfPSF), threshold: threshold, intensity: intensity)
                let rows = MTLSize(width: width, height: tile / lines, depth: atlas.forward.arrayLength)
                let columns = MTLSize(width: width * (tile / lines), height: 1, depth: atlas.inverse.arrayLength)
                let output = MTLSize(width: width, height: 1 + (step - 1) / lines, depth: 1)
                return [
                    Pass(
                        "fourier_tile_rows", bindings: Pass.bindings([atlas.forward, source], buffers: [.value(layout)]), library: .rendering, grid: .threadgroups(rows, threadsPerThreadgroup: group)),
                    Pass(
                        "fourier_tile_columns", bindings: Pass.bindings([atlas.inverse, atlas.forward, spectrum.texture]), library: .rendering,
                        grid: .threadgroups(columns, threadsPerThreadgroup: group)),
                    Pass(
                        "fourier_tile_resolve", bindings: Pass.bindings([destination, source, atlas.inverse], buffers: [.value(layout)]), library: .rendering,
                        grid: .threadgroups(output, threadsPerThreadgroup: group))
                ]
            }
        default: return [Pass.copy(from: source, to: destination)]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var shortSide: Double { max(1, min(width, height)) } }

extension SurfaceEffect where Self == OpticsEffect.BokehDoF { public static var bokehDoF: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.VelocityMotionBlur { public static var velocityMotionBlur: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.AnisotropicKuwahara { public static var anisotropicKuwahara: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.AdaptiveSharpen { public static var adaptiveSharpen: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.Bilateral { public static var bilateral: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.DiffractionPSF { public static var diffractionPSF: Self { Self() } }
extension SurfaceEffect where Self == OpticsEffect.ChromaticFringe { public static var chromaticFringe: Self { Self() } }
