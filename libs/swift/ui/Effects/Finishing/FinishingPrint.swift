internal import Color
internal import Imaging
public import ImagingLayout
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
                    Pass("imaging_structure_tensor", bindings: Pass.bindings([fields.tensor, source]), library: .imaging),
                    Pass("imaging_structure_blur", bindings: Pass.bindings([fields.smoothed, fields.tensor], buffers: [.value(SIMD2<Float>(sigma, 0))]), library: .imaging),
                    Pass("imaging_structure_blur", bindings: Pass.bindings([fields.tensor, fields.smoothed], buffers: [.value(SIMD2<Float>(0, sigma))]), library: .imaging)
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

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            try RenderingError.require([sharpness, threshold, lineWidth, sharpnessScale].allSatisfy(\.isFinite) && sharpness > 0 && threshold >= 0 && lineWidth > 0 && sharpnessScale > 0, .parameters)
            let (width, height) = (textures.destination.width, textures.destination.height)
            let response = try textures.session.resources(of: Coherent_lines.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.ContourResponse")
            }
            let record = Pass.Argument.value(
                Coherent_lines(
                    ink: FinishingEffect.light(ink, in: frame.context, for: source.pixelFormat), paper: FinishingEffect.light(paper, in: frame.context, for: source.pixelFormat),
                    light: .init(Gamut.sRGB.luminanceWeights), width: simd_clamp(lineWidth, 0.25, Float(max(width, height))), threshold: threshold, softness: sharpnessScale / sharpness, coherence: structure.share, fill: max(0, fill)))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let (tensor, preparation) = try structure.passes(source: input, session: textures.session, in: graph)
                return preparation + [
                    Pass("imaging_line_response", bindings: Pass.bindings([response, input, tensor], buffers: [record]), library: .imaging),
                    Pass("imaging_coherent_lines", bindings: Pass.bindings([output, input, response], buffers: [record]), library: .imaging)
                ]
            }
        }
    }

    @MemberwiseInit(.public) public struct Hatching: ComputeEffect, Equatable {
        public var layers: [Hatch_layer]
        public var fallbackAngle: Angle
        public var ink: Color
        public var paper: Color
        public var structure: StructureTensor = StructureTensor()
        public var seed: UInt32 = 0
        public var orientationStrength: Float = 1
        public var toning: Float = 0

        public var authoredColors: Set<Color> { [ink, paper] }

        private func rows(_ layer: Hatch_layer, following: Float, over size: SIMD2<Int>) -> ImageRows {
            let light = Gamut.sRGB.luminanceWeights
            return ImageRows(
                Stripes(
                    spacing: layer.spacing, pitch: layer.pitch, stagger: layer.stagger, angle: layer.angle, hand: fallbackAngle.turned, following: following, crowding: layer.crowding, middle: 0.5,
                    reach: 4, tone: SIMD4(-light, 0), ground: 1, level: 0), over: size)
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let limit = Int(hatch_most_layers)
            let following = orientationStrength.isFinite ? simd_clamp(orientationStrength, 0, 1) : 1
            try RenderingError.require(layers.count <= limit, .capacity(layers.count, limit: limit))
            try RenderingError.require(layers.allSatisfy { $0.spacing.isFinite && $0.spacing >= 1 && $0.pitch.isFinite && $0.pitch > 0 && $0.angle.isFinite }, .parameters)
            let record = ImagingLayout.Hatching(
                ink: FinishingEffect.light(ink, in: frame.context, for: source.pixelFormat), paper: FinishingEffect.light(paper, in: frame.context, for: source.pixelFormat),
                luminance: .init(Gamut.sRGB.luminanceWeights), hand: fallbackAngle.turned, following: following, toning: toning.isFinite ? simd_clamp(toning, 0, 1) : 0, bend: 0,
                relief: hatch_relief_none, layers: UInt32(layers.count), seed: seed)
            let size = SIMD2(source.width, source.height)
            let solving = following > 0 ? layers.map { layer in rows(layer, following: following, over: size) } : []
            let held = try textures.session.resources(of: Self.self, for: (solving.flatMap(\.sizes)), in: graph) { allocator throws(RenderingError) in
                try solving.map { rows throws(RenderingError) in
                    try rows.sizes.map { size throws(RenderingError) in try allocator.texture(width: size.x, height: size.y, pixelFormat: .rgba32Float, label: "Finishing.HatchRows") }
                }
            }
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let (form, preparation): ((any MTLTexture)?, [Pass]) =
                    switch solving.isEmpty {
                    case true: (nil, [])
                    case false: try structure.passes(source: input, session: textures.session, in: graph)
                    }
                let solved = try zip(zip(solving, held), layers).map { rows, layer throws(RenderingError) in
                    try rows.0.passes(into: rows.1, following: form, tone: layer.crowding == .zero ? nil : input)
                }
                func slots(_ textures: [any MTLTexture]) -> [(any MTLTexture)?] { textures + repeatElement(nil, count: limit - textures.count) }
                let bindings = Pass.bindings(
                    [output, input, nil] + slots(solved.map(\.stripes)) + slots(solved.map(\.waves)) + [nil] + slots([]), buffers: [.value(record), .array(layers.isEmpty ? [Hatch_layer()] : layers)])
                return preparation + solved.flatMap(\.passes) + [Pass("imaging_hatching", bindings: bindings, library: .imaging)]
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

        private func record() throws(RenderingError) -> ImagingLayout.Watercolor {
            try RenderingError.require(0...Self.mostSteps ~= steps, .capacity(steps, limit: Self.mostSteps))
            try RenderingError.require(
                wavelength >= 1 && [flattenRadius, water, wavelength, paperRepeat].allSatisfy(\.isFinite) && paperRepeat > 0 && 0...0.25 ~= flow && 0...0.25 ~= spreading && ending >= 0.01
                    && [unevenness, staining, relief, drying, rim, settling, granulation, bare].allSatisfy { 0...1 ~= $0 } && water >= 0 && paperAngle.radians.isFinite, .parameters)
            return ImagingLayout.Watercolor(
                water: water, unevenness: unevenness, wavelength: wavelength, staining: staining, flow: flow, spreading: spreading, relief: relief, drying: drying, rim: rim, settling: settling,
                granulation: granulation, ending: ending, bare: bare, paper_repeat: paperRepeat, paper_angle: paperAngle.turned, seed: seed, paper_white: .init(paperWhite), scattering: scattering)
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

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source, regions].compactMap(\.self))
            let (record, constants) = (Pass.Argument.value(try record()), try mask)
            let (width, height) = (source.width, source.height)
            let planes = try textures.session.resources(of: ImagingLayout.Watercolor.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try ["Wash.0", "Wash.1", "Settled.0", "Settled.1", "Sheet", "Flat"].map { label throws(RenderingError) in
                    try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.Watercolor.\(label)")
                }
            }
            func stage(_ kernel: String, _ textures: [(any MTLTexture)?], constants: FunctionConstants = [:]) -> Pass {
                Pass(kernel, bindings: Pass.bindings(textures, buffers: [record]), library: .imaging, constants: constants)
            }
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in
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

extension FinishingEffect {
    internal static func light(_ color: Color, in context: EffectContext, for format: MTLPixelFormat) -> SIMD4<Float> {
        let light = EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: context.destination.stored(in: format).linear)
        return light * SIMD4(light.w, light.w, light.w, 1)
    }
}
