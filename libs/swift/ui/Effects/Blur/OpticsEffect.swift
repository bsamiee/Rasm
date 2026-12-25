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
    case motion = "motion_blur"
    case kuwahara
    case sharpen
    case bilateral
    case diffraction
    case fringe = "chromatic_fringe"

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

public enum OpticsEffect {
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

        public var drivers: EffectDriver { circleOfConfusion.follows?.drivers ?? [] }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let iris = aperture.record
            let record = BokehBlurRecord(
                radius: circleOfConfusion.record(at: context.time, scale: size.shortSide), iris: iris, fringe: Float(min(max(fringe, -0.5), 0.5)), highlights: Float(max(0, highlightBoost)),
                taps: Float(budget.maxBlurTaps + 5), catEye: Float(min(max(0, catEye), 1)), swirl: Float(swirl.radians))
            return EffectDraw(
                OpticsFunction.bokeh, record, images: [circleOfConfusion.follows?.picture(in: size)?.image], reach: .square(abs(record.radius.value) / min(1, iris.squeeze)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let (record, maximum) = try OpticsEffect.radius(circleOfConfusion, source: source, image: image, context: context)
            let settings = BokehGatherParameters(
                iris: aperture.record, fringe: Float(min(max(fringe, -0.5), 0.5)), cap: maximum, channelScale: SIMD4(repeating: 1), catEye: Float(min(max(0, catEye), 1)), swirl: Float(swirl.radians),
                highlights: Float(max(0, highlightBoost)), border: .clamp, depth: .init())
            try OpticsEffect.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let coverage = try OpticsEffect.radii(like: source, session: session, in: graph)
                let encoding = context.destination.stored(in: source.pixelFormat).displayEncoding
                let frame = EffectFrameRecord(pixel: Float(context.pixelLength), encoding: encoding, size: Int32(MemoryLayout<VaryingRecord>.size))
                let radii = EffectLibrary.pass("bokeh_radius", textures: [coverage, source, image], buffers: [.value(frame), .value(record)])
                let levels = try BokehLevels(settings, width: input.width, height: input.height, isUniform: record.coverage.kind == .constant) { descriptor throws(RenderingError) in
                    try graph.texture(descriptor, label: "Bokeh.Level")
                }
                return try [radii] + ImageOptics.bokeh(input, radius: coverage, settings: settings, into: output, signedRadii: false, levels: levels)
            }
        }
    }

    @MemberwiseInit(.public) public struct VelocityMotionBlur: DrawnEffect {
        public var source: Velocity = .authored(CGVector(dx: 0.04, dy: 0))
        public var shutter: Double = 0.5
        public var taper: CGFloat = 0.5

        public var drivers: EffectDriver { source == .drag ? .drag : [] }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let velocity: SIMD2<Float> =
                switch source {
                case .authored(let velocity): SIMD2(Float(velocity.dx), Float(velocity.dy)) * Float(size.shortSide)
                case .drag: SIMD2(Float(context.interaction.velocity.dx), Float(context.interaction.velocity.dy))
                }
            let record = MotionBlurRecord(velocity: velocity, shutter: Float(min(max(shutter, 0), 2)), taper: Float(min(max(0, taper), 1)), taps: Float(max(1, budget.maxBlurTaps)))
            let travel = record.velocity * (record.shutter * 0.5)
            return EffectDraw(OpticsFunction.motion, record, reach: CGSize(width: CGFloat(abs(travel.x)), height: CGFloat(abs(travel.y))))
        }
    }

    @MemberwiseInit(.public) public struct AnisotropicKuwahara: DrawnEffect {
        public var radius: Varying = Varying(14.0 / 1080)
        public var uniformity: CGFloat = 10 / 1080
        public var sharpness: CGFloat = 8
        public var eccentricity: CGFloat = 1

        public var drivers: EffectDriver { radius.follows?.drivers ?? [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = KuwaharaRecord(
                radius: radius.record(at: context.time, scale: size.shortSide), sharpness: Float(min(max(sharpness, 1), 16)), eccentricity: Float(min(max(0, eccentricity), 2)))
            let support = abs(record.radius.value) * (1 + record.eccentricity)
            return EffectDraw(OpticsFunction.kuwahara, record, images: [radius.follows?.picture(in: size)?.image], reach: .square(max(support, 1.5)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let (record, maximum) = try OpticsEffect.radius(radius, source: source, image: image, context: context)
            try OpticsEffect.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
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

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let luminance = Gamut.sRGB.luminanceWeights
            let record = AdaptiveSharpenParameters(
                luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), amount: Float(min(max(strength, 0), 2)), radius: Float(max(radius, 0) * size.shortSide),
                onset: max(0, contrast?.lowerBound ?? .greatestFiniteMagnitude), ceiling: max(0, contrast?.upperBound ?? .greatestFiniteMagnitude))
            return EffectDraw(OpticsFunction.sharpen, record, reach: .square(record.radius))
        }
    }

    @MemberwiseInit(.public) public struct Bilateral: DrawnEffect {
        public var sigma: CGFloat = 0.14
        public var stepPixels: CGFloat = 1.5

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = BilateralRecord(sigma: Float(max(0.02, sigma)), step: Float(min(max(stepPixels, 0.5), 3)))
            return EffectDraw(OpticsFunction.bilateral, record, reach: .square(record.step))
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
            let record = DiffractionRecord(rays: UInt32(rays), taps: UInt32(count), threshold: Float(max(0, threshold)))
            return EffectDraw(OpticsFunction.diffraction, record, payload: Data(elements: samples + axes), reach: .square(Float(reach)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try OpticsEffect.filter(Self.self, source: source, image: image, destination: destination, context: context, session: session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let shortPixels = Double(min(source.width, source.height))
                let isDisplayP3 = context.destination.stored(in: source.pixelFormat).linear.displayEncoding == .linearDisplayP3
                return try OpticsEffect.diffract(
                    input, into: output, radius: radius * CGFloat(shortPixels), aperture: aperture, threshold: Float(max(0, threshold)), intensity: Float(max(0, intensity)),
                    spectralSpread: min(max(0, spectralSpread), 1), core: max(Double(core) * shortPixels, 1), displayP3: isDisplayP3, session: session, graph: &graph)
            }
        }
    }

    @MemberwiseInit(.public) public struct ChromaticFringe: DrawnEffect {
        public var separation: CGFloat = 4
        public var angle: Angle = .zero
        public var mode: ChromaticMode = .radial
        public var order: CGFloat = 2

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let axis = SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians)))
            let record = ChromaticFringeRecord(axis: mode == .radial ? .zero : axis, separation: Float(separation), order: Float(max(0, order)), taps: Float(max(1, budget.maxBlurTaps)))
            let reach = abs(record.separation) * (mode == .radial ? SIMD2(repeating: 1) : SIMD2(abs(axis.x), abs(axis.y)))
            return EffectDraw(OpticsFunction.fringe, record, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        }
    }

    // --- [ENCODING]

    private static func radius(
        _ radius: Varying, source: any MTLTexture, image: (any MTLTexture)?, context: EffectContext
    ) throws(RenderingError) -> (record: VaryingRecord, maximum: Float) {
        let pixel = Float(context.pixelLength)
        let record = radius.record(at: context.time, scale: Double(min(source.width, source.height)) * Double(pixel))
        let maximum = abs(record.value) / pixel
        try RenderingError.require(maximum.isFinite && maximum < Float(source.device.maximumTexture2DExtent), .parameters)
        try RenderingError.require(radius.follows?.readsPicture != true || image != nil, .requiredInput)
        return (record, maximum)
    }

    private static func radii(like source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
        try session.resources(of: VaryingRecord.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .r32Float, label: "Optics.Radius")
        }
    }

    private static func filter<Owner>(
        _: Owner.Type, source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        _ passes: (_ input: any MTLTexture, _ output: any MTLTexture, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateWrite(inputs: [source, image].compactMap(\.self), device: device)
        try RenderingError.require(session.device === device, .sameDevice)
        let color = context.destination.stored(in: source.pixelFormat)
        let target = context.destination.stored(in: destination.pixelFormat)
        let (width, height, isEncoded, needsEncoding) = (source.width, source.height, color != color.linear, target != color.linear)
        let linear = try session.resources(of: Owner.self, for: (width, height, isEncoded, needsEncoding), in: graph) { allocator throws(RenderingError) in
            let format = PixelContract.sdr.pixelFormat(for: .intermediate)
            return (
                input: isEncoded ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Optics.Source") : nil,
                output: needsEncoding ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Optics.Filtered") : nil
            )
        }
        let imported = linear.input.map { texture in
            EffectLibrary.pass("blur_import_source", textures: [texture, source], buffers: [.value(BlurImportRecord(origin: .zero, encoding: color.displayEncoding))])
        }
        let presented = linear.output.map { texture in
            EffectLibrary.pass("blur_resolve", textures: [destination, texture], buffers: [.value(color.linear.displayEncoding), .value(target.displayEncoding)])
        }
        let filtering = try passes(linear.input ?? source, linear.output ?? destination, &graph)
        try EffectLibrary.encode([imported].compactMap(\.self) + filtering + [presented].compactMap(\.self), into: &graph)
    }

    fileprivate static func diffract(
        _ source: any MTLTexture, into destination: any MTLTexture, radius: CGFloat, aperture: Aperture, threshold: Float, intensity: Float, spectralSpread: Double, core: Double, displayP3: Bool,
        session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        switch (radius.isFinite && radius >= 1, intensity > 0) {
        case (true, true):
            let tile = DiffractionTileRecord.size
            let lines = DiffractionTileRecord.linesPerGroup
            let halfPSF = Int(min(ceil(radius), CGFloat(tile / 4 - 1)))
            let psfSide = 2 * halfPSF + 1
            let step = tile - 2 * halfPSF
            let tilesX = 1 + (source.width - 1) / step
            let tilesY = 1 + (source.height - 1) / step
            let group = MTLSize(width: tile / DiffractionTileRecord.samplesPerLane, height: lines, depth: 1)
            func grid(rows: Int, slices: Int = 1) -> Pass.Grid { .threadgroups(MTLSize(width: 1, height: 1 + (rows - 1) / lines, depth: slices), threadsPerThreadgroup: group) }

            let spectrum = try session.resources(of: DiffractionRecord.self, for: (aperture, halfPSF, core.bitPattern, spectralSpread.bitPattern, displayP3), in: graph) {
                allocator throws(RenderingError) in
                let texture = try allocator.texture(width: tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Spectrum", slices: 2)
                return (texture: texture, submitted: OSAllocatedUnfairLock(initialState: false))
            }
            graph.residency.retain(spectrum.texture)
            switch spectrum.submitted.withLock({ $0 }) {
            case true: ()
            case false:
                let markSubmitted: @Sendable () -> Void = { spectrum.submitted.withLock { $0 = true } }
                try graph.prepare(spectrum.texture, onSubmission: markSubmitted) { graph throws(RenderingError) in
                    let device = session.device
                    let pupil = try session.makeTexture(width: tile, height: tile, pixelFormat: .r32Float, label: "Diffraction.Pupil")
                    let pupilRows = try session.makeTexture(width: tile, height: tile, pixelFormat: .rg32Float, label: "Diffraction.PupilRows")
                    let energy = try session.makeTexture(width: tile / 2 + 1, height: tile, pixelFormat: .r32Float, label: "Diffraction.Energy")
                    let psfSpatial = try session.makeTexture(width: psfSide, height: psfSide, pixelFormat: .rgba32Float, label: "Diffraction.Spatial")
                    let psfRows = try session.makeTexture(width: tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.PSFRows", slices: 2)
                    let quadrature = try ImageColorTable(Self.gaussLegendre16, on: device)
                    let iris = aperture.record
                    let pupilScale = Double(iris.maximumRadius)
                    let matching = try ImageColorTable(Self.cieMatching(scale: 1.22 * pupilScale / core, spectralSpread: spectralSpread, displayP3: displayP3), on: device)
                    let aperturePasses = try IrisDiffractionParameters(iris: iris).passes(quadrature: quadrature, into: pupil)
                    let pupilRowPass = EffectLibrary.pass("diffraction_pupil_rows", textures: [pupilRows, pupil], grid: grid(rows: tile))
                    let pupilEnergyPass = EffectLibrary.pass("diffraction_pupil_energy", textures: [energy, pupilRows], grid: grid(rows: energy.width))
                    let spectralPSF = try ImageDiffraction(matching: matching, spread: SpreadBlock(width: Int32(psfSide), height: Int32(psfSide), left: 0, top: 0)).passes(
                        spectrum: energy, into: psfSpatial)
                    let psfRowPass = EffectLibrary.pass("diffraction_psf_rows", textures: [psfRows, psfSpatial], grid: grid(rows: tile, slices: psfRows.arrayLength))
                    let psfColPass = EffectLibrary.pass("diffraction_psf_columns", textures: [spectrum.texture, psfRows], grid: grid(rows: tile, slices: spectrum.texture.arrayLength))
                    try EffectLibrary.encode(aperturePasses + [pupilRowPass, pupilEnergyPass] + spectralPSF + [psfRowPass, psfColPass], into: &graph)
                }
            }

            let count = tilesX * tilesY
            let capacity = min(count, session.device.maximumTexture2DExtent / tile)
            let atlas = try session.resources(of: OpticsFunction.self, for: capacity, in: graph) { allocator throws(RenderingError) in
                let forward = try allocator.texture(width: capacity * tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Forward", slices: 2)
                let inverse = try allocator.texture(width: capacity * tile, height: tile, pixelFormat: .rgba32Float, label: "Diffraction.Inverse", slices: 2)
                return (forward: forward, inverse: inverse)
            }
            graph.residency.retain(atlas.forward)
            graph.residency.retain(atlas.inverse)
            return stride(from: 0, to: count, by: capacity).flatMap { first -> [Pass] in
                let width = min(capacity, count - first)
                let layout = DiffractionTileRecord(first: UInt32(first), support: UInt32(halfPSF), threshold: threshold, intensity: intensity)
                let rows = MTLSize(width: width, height: tile / lines, depth: atlas.forward.arrayLength)
                let columns = MTLSize(width: width * (tile / lines), height: 1, depth: atlas.inverse.arrayLength)
                let output = MTLSize(width: width, height: 1 + (step - 1) / lines, depth: 1)
                return [
                    EffectLibrary.pass("diffraction_image_rows", textures: [atlas.forward, source], buffers: [.value(layout)], grid: .threadgroups(rows, threadsPerThreadgroup: group)),
                    EffectLibrary.pass("diffraction_convolve_columns", textures: [atlas.inverse, atlas.forward, spectrum.texture], grid: .threadgroups(columns, threadsPerThreadgroup: group)),
                    EffectLibrary.pass("diffraction_image_finish", textures: [destination, source, atlas.inverse], buffers: [.value(layout)], grid: .threadgroups(output, threadsPerThreadgroup: group))
                ]
            }
        default: return [Pass.copy(from: source, to: destination)]
        }
    }

    private static let gaussLegendre16: [SIMD4<Float>] = {
        let count = 16
        let half = count / 2
        let pairs: [(Double, Double)] = (0..<half).map { index in
            let initial = cos(.pi * (Double(index) + 0.75) / (Double(count) + 0.5))
            let (root, derivative) = (0..<8).reduce((initial, 1.0)) { state, _ in
                let x = state.0
                let (pN, pPrev) = (1...count).reduce((1.0, 0.0)) { poly, k in (((Double(2 * k - 1) * x * poly.0) - Double(k - 1) * poly.1) / Double(k), poly.0) }
                let dP = Double(count) * (x * pN - pPrev) / (x * x - 1)
                return (x - pN / dP, dP)
            }
            let weight = 2 / ((1 - root * root) * derivative * derivative)
            return (root, weight)
        }
        let negative = pairs.map { SIMD4<Float>(Float(-$0.0), Float($0.1), 0, 0) }
        let positive = pairs.reversed().map { SIMD4<Float>(Float($0.0), Float($0.1), 0, 0) }
        return negative + positive
    }()

    private static func cieMatching(scale: Double, spectralSpread: Double, displayP3: Bool) -> [SIMD4<Float>] {
        switch spectralSpread > 0 {
        case false: [SIMD4<Float>(1, 1, 1, Float(scale))]
        case true:
            {
                let gamut: Gamut = displayP3 ? .displayP3 : .sRGB
                func lobe(_ x: Double, _ mu: Double, _ low: Double, _ high: Double) -> Double {
                    let t = (x - mu) * (x < mu ? low : high)
                    return exp(-0.5 * t * t)
                }
                let samples: [(nm: Double, rgb: SIMD3<Double>)] = stride(from: 400.0, through: 700.0, by: 10.0).map { nm in
                    let xBar = 1.056 * lobe(nm, 599.8, 0.0264, 0.0323) + 0.362 * lobe(nm, 442.0, 0.0624, 0.0374) - 0.065 * lobe(nm, 501.1, 0.0490, 0.0382)
                    let yBar = 0.821 * lobe(nm, 568.8, 0.0213, 0.0247) + 0.286 * lobe(nm, 530.9, 0.0613, 0.0322)
                    let zBar = 1.217 * lobe(nm, 437.0, 0.0845, 0.0278) + 0.681 * lobe(nm, 459.0, 0.0385, 0.0725)
                    return (nm, PerceptualColor(xyz: SIMD3(xBar, yBar, zBar)).linear(gamut))
                }
                let total = samples.reduce(SIMD3<Double>.zero) { sum, sample in sum + sample.rgb }
                return samples.map { sample in
                    let normalized = sample.rgb / total
                    let wavelengthScale = scale / (1 + (sample.nm / 550 - 1) * spectralSpread)
                    return SIMD4<Float>(Float(normalized.x), Float(normalized.y), Float(normalized.z), Float(wavelengthScale))
                }
            }()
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
