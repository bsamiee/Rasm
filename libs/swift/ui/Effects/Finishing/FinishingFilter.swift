internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    // --- [IMAGE_FILTERS]

    @MemberwiseInit(.public) public struct GuidedFilter: ComputeEffect {
        public var radius: UInt16
        public var edgeTolerance: Float
        public var guide: (any MTLTexture)? = nil
        public var downsample: Int = 4

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source, guide].compactMap(\.self))
            switch radius {
            case 0: try EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
            default:
                let smoothing = imaging_guided_filter(radius: Int(radius), tolerance: edgeTolerance, reduction: downsample)
                try EffectLibrary.filter(Self.self, source: source, image: guide, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                    input, output, _ throws(RenderingError) in [.plan(smoothing.plan(of: input, guide: guide, into: output))]
                }
            }
        }
    }

    @MemberwiseInit(.public) public struct Detail: ComputeEffect {
        public var gains: [Detail_gain]
        public var edgeThreshold: Float
        public var shadows: Float
        public var highlights: Float
        public var contrast: SIMD2<Float> = .one
        public var lift: SIMD2<Float> = .zero
        public var noise: Float = 0.02

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let tone = Local_tone(
                contrast: contrast, lift: lift, detail: SIMD2(1 - simd_clamp(shadows, 0, 1), 1 - simd_clamp(highlights, 0, 1)), edge: edgeThreshold, noise: noise)
            try EffectLibrary.filter(
                Self.self, source: textures.content(), destination: textures.destination, context: frame.context, session: textures.session, into: &graph
            ) { input, output, _ throws(RenderingError) in [.plan(tone.plan(of: input, gains: gains, into: output))] }
        }
    }

    @MemberwiseInit(.public) public struct Dehaze: ComputeEffect {
        public enum Haze: Sendable {
            case measured
            case depth(any MTLTexture, density: Float)
        }

        public var haze: Haze = .measured
        public var air: SIMD3<Float>? = nil
        public var strength: Float
        public var minimumTransmission: Float = 0.1
        public var refinement: GuidedFilter? = nil

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let tone = Local_tone(contrast: .one, haze: .init(removing: simd_clamp(strength, 0, 1), air: air ?? .one, minimumTransmission: minimumTransmission))
            try EffectLibrary.filter(
                Self.self, source: textures.content(), destination: textures.destination, context: frame.context, session: textures.session, into: &graph
            ) { input, output, graph throws(RenderingError) in
                func cleared(reading measures: [local_tone_role: any MTLTexture] = [:], density: Float = 0) -> Pass {
                    .plan(tone.plan(of: input, density: density, measuresAir: air == nil, reading: measures, into: output))
                }
                switch (haze, refinement) {
                case (.measured, _): return [cleared()]
                case (.depth(let distances, let density), nil): return [cleared(reading: [.depth: distances], density: density)]
                case (.depth(let distances, let density), let filter?):
                    let veils = try textures.session.resources(of: Self.self, for: (distances.width, distances.height), in: graph) { allocator throws(RenderingError) in
                        (
                            stated: try allocator.texture(width: distances.width, height: distances.height, pixelFormat: .r16Float, label: "Finishing.Veil"),
                            refined: try allocator.texture(width: distances.width, height: distances.height, pixelFormat: .r16Float, label: "Finishing.VeilRefined")
                        )
                    }
                    let smoothing = imaging_guided_filter(radius: Int(max(1, filter.radius)), tolerance: filter.edgeTolerance, reduction: filter.downsample, averagesRedAlone: true)
                    return [
                        .plan(Depth_veil(density: density).plan(of: distances, into: veils.stated)),
                        .plan(smoothing.plan(of: veils.stated, guide: filter.guide ?? input, into: veils.refined)), cleared(reading: [.veil: veils.refined])
                    ]
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
