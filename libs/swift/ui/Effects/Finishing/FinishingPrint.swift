internal import Color
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    @MemberwiseInit(.public) public struct StructureTensor: Equatable, Sendable {
        public var coherence: Float = 0.5
        public var baseSigma: Float = 0.65
        public var coherenceScale: Float = 1.85

        fileprivate var share: Float { coherence.isFinite ? simd_clamp(coherence, 0, 1) : 0.5 }

        fileprivate func passes(source: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> (tensor: any MTLTexture, passes: [Pass]) {
            let (width, height) = (source.width, source.height)
            let sigma = max(Float.ulpOfOne, baseSigma) + max(0, coherenceScale) * share
            let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                (
                    tensor: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.StructureTensor"),
                    smoothed: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.TensorRows")
                )
            }
            return (
                fields.tensor,
                [
                    Pass("structure_tensor", bindings: Pass.bindings([fields.tensor, source]), library: .rendering),
                    Pass("structure_blur", bindings: Pass.bindings([fields.smoothed, fields.tensor], buffers: [.value(SIMD2<Float>(sigma, 0))]), library: .rendering),
                    Pass("structure_blur", bindings: Pass.bindings([fields.tensor, fields.smoothed], buffers: [.value(SIMD2<Float>(0, sigma))]), library: .rendering)
                ]
            )
        }
    }

    @MemberwiseInit(.public) public struct Contours: ComputeEffect, Equatable {
        public var sharpness: Float
        public var threshold: Float
        public var lineWidth: Float
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var sharpnessScale: Float = 0.035
        public var fill: Float = 0

        public var authoredColors: Set<Color> { [ink, paper] }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            try RenderingError.require([sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
            let (width, height) = (destination.width, destination.height)
            let response = try session.resources(of: CoherentLineParameters.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.ContourResponse")
            }
            let record = Pass.Argument.value(
                CoherentLineParameters(
                    ink: Self.light(ink, in: context, for: source.pixelFormat), paper: Self.light(paper, in: context, for: source.pixelFormat),
                    width: simd_clamp(lineWidth, 0.25, Float(max(width, height))), threshold: threshold, softness: sharpnessScale / sharpness, coherence: structure.share, fill: max(0, fill)))
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, graph throws(RenderingError) in
                let (tensor, preparation) = try structure.passes(source: input, session: session, in: graph)
                return preparation + [
                    Pass("line_response", bindings: Pass.bindings([response, input, tensor], buffers: [record]), library: .rendering),
                    Pass("coherent_lines", bindings: Pass.bindings([output, input, response], buffers: [record]), library: .rendering)
                ]
            }
        }
    }

    @MemberwiseInit(.public) public struct HatchLayer: Equatable, Sendable {
        public var angle: Angle
        public var spacing: Float
        public var length: Float
        public var pressure: Float
        public var onset: Float
        public var softness: Float
        public var jitter: Float
        public var shortening: Float = 0.5
        public var thinning: Float = 0.45
        public var taper: Float = 0.4

        fileprivate func record() throws(RenderingError) -> HatchLayerParameters {
            try RenderingError.require(
                angle.radians.isFinite && [spacing, length, pressure, softness].allSatisfy { value in value.isFinite && value > 0 } && onset.isFinite && jitter.isFinite, .parameters)
            try RenderingError.require(length <= Float(hatch_most_ratio) * max(1, spacing), .parameters)
            return HatchLayerParameters(
                angle: angle.turned, spacing: max(1, spacing), length: length, width: min(pressure, max(1, spacing)), onset: simd_clamp(onset, 0, 1), softness: softness,
                jitter: simd_clamp(jitter, 0, 1), shortening: simd_clamp(shortening, 0, 1), thinning: simd_clamp(thinning, 0, 1), taper: simd_clamp(taper, 0, 1))
        }
    }

    @MemberwiseInit(.public) public struct Hatching: ComputeEffect, Equatable {
        public var layers: [HatchLayer]
        public var fallbackAngle: Angle
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var seed: UInt32 = 0
        public var orientationStrength: Float = 1

        public var authoredColors: Set<Color> { [ink, paper] }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            let strength = orientationStrength.isFinite ? simd_clamp(orientationStrength, 0, 1) : 1
            let strokes = try layers.map { layer throws(RenderingError) in try layer.record() }
            try RenderingError.require(strokes.count <= Int(hatch_most_layers), .capacity(strokes.count, limit: Int(hatch_most_layers)))
            let weights = Gamut.sRGB.luminanceWeights
            let record = HatchingParameters(
                ink: Contours.light(ink, in: context, for: source.pixelFormat), paper: Contours.light(paper, in: context, for: source.pixelFormat),
                luminance: .init(x: weights.x, y: weights.y, z: weights.z), angle: fallbackAngle.turned, following: strength, layers: UInt32(strokes.count), seed: seed)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, graph throws(RenderingError) in
                let (tensor, preparation): ((any MTLTexture)?, [Pass]) =
                    switch strength > 0 && !strokes.isEmpty {
                    case true: try structure.passes(source: input, session: session, in: graph)
                    case false: (nil, [])
                    }
                let layers = Pass.Argument.array(strokes.isEmpty ? [HatchLayerParameters()] : strokes)
                return preparation + [Pass("hatching", bindings: Pass.bindings([output, input, tensor], buffers: [.value(record), layers]), library: .rendering)]
            }
        }
    }

    @MemberwiseInit(.public) public struct Watercolor: ComputeEffect {
        public var paperHeight: any MTLTexture
        public var flattenRadius: Float = 0
        public var steps: Int = 96
        public var water: Float = 0.6
        public var unevenness: Float = 0.5
        public var wavelength: Float = 60
        public var staining: Float = 0.6
        public var flow: Float = 0.22
        public var spreading: Float = 0.05
        public var relief: Float = 0.07
        public var drying: Float = 0.004
        public var rim: Float = 0.08
        public var settling: Float = 0.012
        public var granulation: Float = 1
        public var ending: Float = 0.25
        public var bare: Float = 0.07
        public var regions: (any MTLTexture)? = nil
        public var paperRepeat: Float = 1
        public var paperAngle: Angle = .zero
        public var paperWhite: SIMD3<Float> = .one
        public var scattering: Float = 0
        public var seed: UInt32 = 0

        private static let mostSteps = 512

        private func record() throws(RenderingError) -> WatercolorParameters {
            try RenderingError.require(0...Self.mostSteps ~= steps, .capacity(steps, limit: Self.mostSteps))
            try RenderingError.require(
                wavelength >= 1 && [flattenRadius, water, wavelength, paperRepeat].allSatisfy(\.isFinite) && paperRepeat > 0 && 0...0.25 ~= flow && 0...0.25 ~= spreading && ending >= 0.01
                    && [unevenness, staining, relief, drying, rim, settling, granulation, bare].allSatisfy { 0...1 ~= $0 } && water >= 0 && paperAngle.radians.isFinite, .parameters)
            return WatercolorParameters(
                water: water, unevenness: unevenness, wavelength: wavelength, staining: staining, flow: flow, spreading: spreading, relief: relief, drying: drying, rim: rim, settling: settling,
                granulation: granulation, ending: ending, bare: bare, paperRepeat: paperRepeat, paperAngle: paperAngle.turned, seed: seed, paperWhite: .init(paperWhite), scattering: scattering)
        }

        private var mask: FunctionConstants {
            get throws(RenderingError) {
                let kinds: (numbers: UInt32, labels: UInt32) =
                    switch regions?.pixelFormat {
                    case nil: (0, 0)
                    case .r8Uint, .r16Uint, .r32Uint: (0, 1)
                    case .r8Unorm, .r16Unorm, .r16Float, .r32Float: (1, 0)
                    case let format?: throw .unmet(.pixelFormat(format))
                    }
                return [Int(region_constant_numbers): .uint32(kinds.numbers), Int(region_constant_labels): .uint32(kinds.labels)]
            }
        }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source, regions].compactMap(\.self))
            let (record, constants) = (Pass.Argument.value(try record()), try mask)
            let (width, height) = (source.width, source.height)
            let planes = try session.resources(of: WatercolorParameters.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try ["Wash.0", "Wash.1", "Settled.0", "Settled.1", "Sheet", "Flat"].map { label throws(RenderingError) in
                    try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.Watercolor.\(label)")
                }
            }
            func stage(_ kernel: String, _ textures: [(any MTLTexture)?], constants: FunctionConstants = [:]) -> Pass {
                Pass(kernel, bindings: Pass.bindings(textures, buffers: [record]), library: .rendering, constants: constants)
            }
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                var flat = ImageKuwahara.flat(radius: 0.5 * flattenRadius)
                flat.regions = regions
                let flattened = flattenRadius > 0 ? try flat.passes(from: input, into: planes[5]) : []
                let picture = flattenRadius > 0 ? planes[5] : input
                let laid = stage("watercolor_laid", [planes[0], planes[2], planes[4], picture, paperHeight])
                let spread = (0..<steps).map { step in
                    let (from, to) = (step % 2, (step + 1) % 2)
                    return stage("watercolor_spread", [planes[to], planes[2 + to], planes[from], planes[2 + from], planes[4], regions], constants: constants)
                }
                return flattened + [laid] + spread + [stage("watercolor_dried", [output, picture, planes[steps % 2], planes[2 + steps % 2]])]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FinishingEffect.Contours {
    fileprivate static func light(_ color: Color, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let light = EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: context.destination.stored(in: format).linear)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
