internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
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

// --- [MODELS] --------------------------------------------------------------------------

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

    internal var circumradius: Double {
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

public enum OpticsEffect: DrawnEffect {
    public enum ChromaticMode: CaseIterable, Sendable {
        case radial
        case directional
    }

    public enum Velocity: Equatable, Sendable {
        case authored(CGVector)
        case drag
    }

    case bokehDoF(
        circleOfConfusion: Varying = 0.006, aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 1), fringe: CGFloat = 0, highlightBoost: CGFloat = 0, catEye: CGFloat = 0,
        swirl: Angle = .zero)
    case velocityMotionBlur(source: Velocity = .authored(CGVector(dx: 0.04, dy: 0)), shutter: Double = 0.5, taper: CGFloat = 0.5)
    case anisotropicKuwahara(radius: Varying = Varying(14.0 / 1080), uniformity: CGFloat = 10 / 1080, sharpness: CGFloat = 8, eccentricity: CGFloat = 1)
    case adaptiveSharpen(strength: CGFloat = 0.5, radius: CGFloat = 1 / 1080, contrast: ClosedRange<Float>? = 0.2...0.85)
    case bilateral(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5)
    case diffractionPSF(
        radius: CGFloat = 32 / 1080, aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 0), threshold: CGFloat = 0, intensity: CGFloat = 1, spectralSpread: Double = 1,
        core: CGFloat = 2 / 1080)
    case chromaticFringe(separation: CGFloat = 4, angle: Angle = .zero, mode: ChromaticMode = .radial, order: CGFloat = 2)

    public var drivers: EffectDriver {
        switch self {
        case .velocityMotionBlur(.drag, _, _): .drag
        case .bokehDoF(let radius, _, _, _, _, _), .anisotropicKuwahara(let radius, _, _, _): radius.follows?.drivers ?? []
        case .velocityMotionBlur(.authored, _, _), .adaptiveSharpen, .bilateral, .diffractionPSF, .chromaticFringe: []
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try encode(source: source, image: image, destination: destination, context: context, budget: budget, session: ComputeEffectSession(device: graph.commandQueue.device), into: &graph) }

    private func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let radius: Varying?
        switch self {
        case .bokehDoF(let value, _, _, _, _, _) where isEnabled(context: context, budget: budget): radius = value
        case .anisotropicKuwahara(let value, _, _, _) where isEnabled(context: context, budget: budget): radius = value
        case .diffractionPSF where isEnabled(context: context, budget: budget): radius = nil
        default:
            let effect = isEnabled(context: context, budget: budget) ? draw(in: context.size(of: destination), context: context, budget: budget) : .unchanged
            try effect.encode(source: source, destination: destination, context: context, into: &graph, image: image)
            return
        }
        let pixel = Float(context.pixelLength)
        let device = graph.commandQueue.device
        try destination.validateWrite(inputs: [source] + (image.map { [$0] } ?? []), device: device)
        try RenderingError.require(pixel.isFinite && pixel > 0, .parameters)
        try RenderingError.require(session.device === device, .sameDevice)

        let color = context.destination.stored(in: source.pixelFormat)
        let target = context.destination.stored(in: destination.pixelFormat)
        let encoding = color.displayEncoding
        let targetEncoding = target.displayEncoding
        let (width, height) = (source.width, source.height)
        let importSource = color != color.linear
        let resolve = target != color.linear
        let textures = try session.resources(of: Self.self, for: (width, height, importSource, resolve, radius != nil), in: graph) { allocator throws(RenderingError) in
            let format = PixelContract.sdr.pixelFormat(for: .intermediate)
            let input = importSource ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Optics.Source") : nil
            let filtered = resolve ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Optics.Filtered") : nil
            let coverage = radius == nil ? nil : try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Optics.Radius")
            return (input: input, filtered: filtered, coverage: coverage)
        }
        let input = textures.input ?? source
        let output = textures.filtered ?? destination
        let imported = textures.input.map { texture in EffectLibrary.pass("blur_import_source", textures: [texture, source], buffers: [.value(BlurImportRecord(origin: .zero, encoding: encoding))]) }
        let presented = textures.filtered.map { texture in EffectLibrary.pass("blur_resolve", textures: [destination, texture], buffers: [.value(color.linear.displayEncoding), .value(targetEncoding)])
        }
        let filtering: [Pass]
        let shortPixels = Double(min(width, height))
        let shortSide = shortPixels * Double(pixel)
        switch (self, radius, textures.coverage) {
        case (.bokehDoF(_, let aperture, let fringe, let highlights, let catEye, let swirl), let radius?, let coverage?):
            let record = radius.record(at: context.time, scale: budget.sampleScale * shortSide)
            let maximum = abs(record.value) / pixel
            try RenderingError.require(maximum.isFinite && maximum < Float(device.maximumTexture2DExtent), .parameters)
            try RenderingError.require(radius.follows?.picture == nil || image != nil, .requiredInput)
            let frame = EffectFrameRecord(pixel: pixel, encoding: encoding, size: Int32(MemoryLayout<VaryingRecord>.size))
            let radii = EffectLibrary.pass("bokeh_radius", textures: [coverage, source, image], buffers: [.value(frame), .value(record)])
            let settings = BokehGatherParameters(
                iris: aperture.record, fringe: Float(min(max(fringe, -0.5), 0.5)), cap: maximum, channelScale: SIMD4(repeating: 1), catEye: Float(min(max(0, catEye), 1)), swirl: Float(swirl.radians),
                highlights: Float(max(0, highlights)), border: .clamp, depth: .init())
            let minimum = record.coverage.kind == .constant ? coverage : nil
            filtering = [radii] + (try Self.defocus(input, radius: coverage, settings: settings, into: output, minimum: minimum, session: session, graph: &graph))
        case (.anisotropicKuwahara(_, let uniformity, let sharpness, let eccentricity), let radius?, let coverage?):
            let record = radius.record(at: context.time, scale: budget.sampleScale * shortSide)
            let maximum = abs(record.value) / pixel
            try RenderingError.require(maximum.isFinite && maximum < Float(device.maximumTexture2DExtent), .parameters)
            try RenderingError.require(radius.follows?.picture == nil || image != nil, .requiredInput)
            let follows = record.coverage.kind == .constant ? nil : radius.follows
            let field = try follows.map { authored throws(RenderingError) in
                let working = context.withTime(context.time, destination: color)
                try authored.draw(in: working.size(of: coverage), context: working, budget: budget).encode(source: source, destination: coverage, context: working, into: &graph, image: image)
                return coverage
            }
            let constant = record.coverage.inverted != 0 ? 1 - record.coverage.shape.x : record.coverage.shape.x
            let fixed = abs(record.least + (1 - record.least) * min(max(0, constant), 1))
            filtering = try ImageKuwahara.sectors(
                radius: field == nil ? maximum * fixed : maximum, uniformity: Float(max(0, uniformity) * shortPixels / 3), sharpness: Float(min(max(sharpness, 1), 16)),
                eccentricity: Float(min(max(0, eccentricity), 2)), coverage: field, least: record.least
            ).passes(from: input, into: output)
        case (.diffractionPSF(let reach, let aperture, let threshold, let intensity, let spectralSpread, let core), nil, nil):
            filtering = try Self.diffract(
                input, into: output, radius: reach * CGFloat(shortPixels) * budget.sampleScale, aperture: aperture, threshold: Float(max(0, threshold)), intensity: Float(max(0, intensity)),
                spectralSpread: min(max(0, spectralSpread), 1), core: max(Double(core) * shortPixels, 1), displayP3: color.linear.displayEncoding == .linearDisplayP3, session: session, graph: &graph)
        default: throw .init(.unmet(.effectCase))
        }
        try EffectLibrary.encode([imported].compactMap(\.self) + filtering + [presented].compactMap(\.self), into: &graph)
    }

    private static func diffract(
        _ source: any MTLTexture, into destination: any MTLTexture, radius: CGFloat, aperture: Aperture, threshold: Float, intensity: Float, spectralSpread: Double, core: Double, displayP3: Bool,
        session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        switch (radius.isFinite && radius >= 1, intensity > 0) {
        case (true, true):
            let tile = Int(shader_diffraction_tile_size)
            let lines = Int(shader_diffraction_lines_per_group)
            let halfPSF = Int(min(ceil(radius), CGFloat(tile / 4 - 1)))
            let psfSide = 2 * halfPSF + 1
            let step = tile - 2 * halfPSF
            let tilesX = 1 + (source.width - 1) / step
            let tilesY = 1 + (source.height - 1) / step
            let group = MTLSize(width: tile / Int(shader_diffraction_samples_per_lane), height: lines, depth: 1)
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
                    let matching = try ImageColorTable(Self.cieMatching(scale: 1.22 * aperture.circumradius / core, spectralSpread: spectralSpread, displayP3: displayP3), on: device)
                    let aperturePass = try ImagePointSpread.aperture(iris: aperture.record, quadrature: quadrature).pass(into: pupil)
                    let pupilRowPass = EffectLibrary.pass("diffraction_pupil_rows", textures: [pupilRows, pupil], grid: grid(rows: tile))
                    let pupilEnergyPass = EffectLibrary.pass("diffraction_pupil_energy", textures: [energy, pupilRows], grid: grid(rows: energy.width))
                    let spectralPSF = try ImageDiffraction(matching: matching, spread: SpreadBlock(width: Int32(psfSide), height: Int32(psfSide), left: 0, top: 0)).passes(
                        spectrum: energy, into: psfSpatial)
                    let psfRowPass = EffectLibrary.pass("diffraction_psf_rows", textures: [psfRows, psfSpatial], grid: grid(rows: tile, slices: psfRows.arrayLength))
                    let psfColPass = EffectLibrary.pass("diffraction_psf_columns", textures: [spectrum.texture, psfRows], grid: grid(rows: tile, slices: spectrum.texture.arrayLength))
                    try EffectLibrary.encode([aperturePass, pupilRowPass, pupilEnergyPass] + spectralPSF + [psfRowPass, psfColPass], into: &graph)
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
                let gamut: ColorGamut = displayP3 ? .displayP3 : .sRGB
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

    private static func defocus(
        _ source: any MTLTexture, radius: any MTLTexture, settings: BokehGatherParameters, into destination: any MTLTexture, minimum: (any MTLTexture)?, session: ComputeEffectSession,
        graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let (width, height) = (source.width, source.height)
        let reach = settings.iris.circumradius / min(1, settings.iris.squeeze)
        let extent = settings.cap * reach
        let levels = Int.bitWidth - min(width, height).leadingZeroBitCount - 1
        let reduction = Int(min(Float(max(0, levels - 6)), ceil(log2(max(1, extent / 5)))))
        switch reduction {
        case ...0: return try ImageOptics.bokeh(source, radius: radius, settings: settings, into: destination, minimum: minimum)
        default:
            let finer = minimum == nil ? max(1, reduction - 1) : reduction
            let workspace = try session.resources(of: BokehGatherParameters.self, for: (width, height, reduction, finer), in: graph) { allocator throws(RenderingError) in
                let color = try allocator.pyramid(width: width / 2, height: height / 2, pixelFormat: .rgba16Float, levels: reduction)
                let radii = try allocator.pyramid(width: width / 2, height: height / 2, pixelFormat: .r32Float, levels: reduction)
                let filtered = try (finer...reduction).map { level throws(RenderingError) in
                    try allocator.texture(width: width >> level, height: height >> level, pixelFormat: .rgba16Float, label: "Bokeh.Defocus")
                }
                return (color: color, radii: radii, filtered: filtered)
            }
            graph.residency.retain(workspace.color.texture)
            graph.residency.retain(workspace.radii.texture)
            let colors = [source] + workspace.color.levels
            let radii = [radius] + workspace.radii.levels
            let decimated = (0..<reduction).map { index in Pass("bokeh_reduce", bindings: Pass.bindings([colors[index + 1], radii[index + 1], colors[index], radii[index]]), library: .rendering) }
            let gathered = try zip(finer...reduction, workspace.filtered).map { level, result throws(RenderingError) -> [Pass] in
                let reducedColor = colors[level]
                let reducedRadius = radii[level]
                var scaled = settings
                scaled.cap *= Float(reducedColor.height) / Float(height)
                scaled.cap = level < reduction ? min(scaled.cap, 5 / reach) : scaled.cap
                return try ImageOptics.bokeh(reducedColor, radius: reducedRadius, settings: scaled, into: result, minimum: minimum.map { _ in reducedRadius })
            }
            let resolved = Pass(
                "bokeh_resolve", bindings: Pass.bindings([destination, source, radius, workspace.filtered[0], workspace.filtered[reduction - finer]], buffers: [.value(settings.channelScale)]),
                library: .rendering)
            return decimated + gathered.flatMap(\.self) + [resolved]
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let shortSide = Double(max(1, min(size.width, size.height)))
        switch self {
        case .bokehDoF(let circleOfConfusion, let aperture, let fringe, let highlightBoost, let catEye, let swirl):
            let iris = aperture.record
            let record = BokehBlurRecord(
                radius: circleOfConfusion.record(at: context.time, scale: budget.sampleScale * shortSide), iris: iris, fringe: Float(min(max(fringe, -0.5), 0.5)),
                highlights: Float(max(0, highlightBoost)), taps: Float(budget.maxBlurTaps + 5), catEye: Float(min(max(0, catEye), 1)), swirl: Float(swirl.radians))
            return EffectDraw(OpticsFunction.bokeh, record, images: [circleOfConfusion.follows?.picture?.image], reach: Self.square(abs(record.radius.value) / min(1, iris.squeeze)))
        case .velocityMotionBlur(let source, let shutter, let taper):
            let velocity: SIMD2<Float> =
                switch source {
                case .authored(let velocity): SIMD2(Float(velocity.dx), Float(velocity.dy)) * Float(shortSide)
                case .drag: SIMD2(Float(context.interaction.velocity.dx), Float(context.interaction.velocity.dy))
                }
            let record = MotionBlurRecord(velocity: velocity * scale, shutter: Float(min(max(shutter, 0), 2)), taper: Float(min(max(0, taper), 1)), taps: Float(max(1, budget.maxBlurTaps)))
            let travel = record.velocity * (record.shutter * 0.5)
            return EffectDraw(OpticsFunction.motion, record, reach: CGSize(width: CGFloat(abs(travel.x)), height: CGFloat(abs(travel.y))))
        case .anisotropicKuwahara(let radius, _, let sharpness, let eccentricity):
            let record = KuwaharaRecord(
                radius: radius.record(at: context.time, scale: budget.sampleScale * shortSide), sharpness: Float(min(max(sharpness, 1), 16)), eccentricity: Float(min(max(0, eccentricity), 2)))
            let support = abs(record.radius.value) * (1 + record.eccentricity)
            return EffectDraw(OpticsFunction.kuwahara, record, images: [radius.follows?.picture?.image], reach: Self.square(max(support, 1.5)))
        case .adaptiveSharpen(let strength, let radius, let contrast):
            let luminance = PerceptualColor.rec709LuminanceWeightsFloat
            let record = AdaptiveSharpenParameters(
                luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), amount: Float(min(max(strength, 0), 2)) * scale, radius: Float(max(radius, 0) * shortSide),
                onset: max(0, contrast?.lowerBound ?? .greatestFiniteMagnitude), ceiling: max(0, contrast?.upperBound ?? .greatestFiniteMagnitude))
            return EffectDraw(OpticsFunction.sharpen, record, reach: Self.square(record.radius))
        case .bilateral(let sigma, let stepPixels):
            let record = BilateralRecord(sigma: Float(max(0.02, sigma)), step: Float(min(max(stepPixels, 0.5), 3)))
            return EffectDraw(OpticsFunction.bilateral, record, reach: Self.square(record.step))
        case .diffractionPSF(let radius, let aperture, let threshold, let intensity, let spread, let core):
            let sides = min(max(aperture.blades, 3), 12)
            let rays = sides.isMultiple(of: 2) ? sides : 2 * sides
            let reach = Double(max(0, radius)) * shortSide * budget.sampleScale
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
            let scale = SIMD3<Double>(repeating: 1) + (spectrum / spectrum.y - 1) * min(max(0, spread), 1)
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
            return EffectDraw(OpticsFunction.diffraction, record, payload: Data(elements: samples + axes), reach: Self.square(Float(reach)))
        case .chromaticFringe(let separation, let angle, let mode, let order):
            let axis = SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians)))
            let record = ChromaticFringeRecord(axis: mode == .radial ? .zero : axis, separation: Float(separation) * scale, order: Float(max(0, order)), taps: Float(max(1, budget.maxBlurTaps)))
            let reach = abs(record.separation) * (mode == .radial ? SIMD2(repeating: 1) : SIMD2(abs(axis.x), abs(axis.y)))
            return EffectDraw(OpticsFunction.fringe, record, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        }
    }

    private static func square(_ side: Float) -> CGSize { CGSize(width: CGFloat(side), height: CGFloat(side)) }
}
