internal import Imaging
internal import ImagingLayout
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
                let smoothing = ImageGuidedFilter(radius: Int(radius), tolerance: edgeTolerance, downsample: downsample)
                try EffectLibrary.filter(Self.self, source: source, image: guide, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                    input, output, _ throws(RenderingError) in try smoothing.passes(from: input, guide: guide, into: output)
                }
            }
        }
    }

    @MemberwiseInit(.public) public struct Detail: ComputeEffect {
        public var gains: [Float]
        public var edgeThreshold: Float
        public var shadows: Float
        public var highlights: Float
        public var contrast: SIMD2<Float> = .one
        public var lift: SIMD2<Float> = .zero
        public var noise: Float = 0.02

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try RenderingError.require(!gains.isEmpty && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, .parameters)
            var tone = ImageLocalTone(gains: gains.map { gain in gain - 1 })
            (tone.edge, tone.contrast, tone.lift, tone.noise) = (edgeThreshold, contrast, lift, noise)
            tone.detail = SIMD2(1 - simd_clamp(shadows, 0, 1), 1 - simd_clamp(highlights, 0, 1))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in try tone.passes(from: input, into: output)
            }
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
            let source = try textures.content()
            let share: (any MTLTexture)? =
                switch haze {
                case .measured: nil
                case .depth(let distances, let density):
                    try { () throws(RenderingError) in
                        try textures.destination.requireExtent(of: [distances])
                        try RenderingError.require(density.isFinite && density >= 0, .parameters)
                        return try textures.session.resources(of: Depth_veil.self, for: (distances.width, distances.height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: distances.width, height: distances.height, pixelFormat: .r16Float, label: "Finishing.Veil")
                        }
                    }()
                }
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                switch (haze, share) {
                case (.depth(let distances, let density), let share?):
                    let measured = Pass("imaging_depth_veil", bindings: Pass.bindings([share, distances], buffers: [.value(Depth_veil(density: density))]), library: .imaging)
                    let refined = try refinement.map { filter throws(RenderingError) in
                        let veil = try textures.session.resources(of: GuidedFilter.self, for: (share.width, share.height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: share.width, height: share.height, pixelFormat: .r16Float, label: "Finishing.VeilRefined")
                        }
                        let smoothing = ImageGuidedFilter(radius: Int(max(1, filter.radius)), tolerance: filter.edgeTolerance, downsample: filter.downsample, averagesRedAlone: true)
                        return (veil: veil, passes: try smoothing.passes(from: share, guide: filter.guide ?? input, into: veil))
                    }
                    return try [measured] + (refined?.passes ?? []) + tone(veiledBy: .given(refined?.veil ?? share)).passes(from: input, into: output)
                case (.depth, nil), (.measured, _): return try tone(veiledBy: .measured).passes(from: input, into: output)
                }
            }
        }

        private func tone(veiledBy veil: ImageLocalTone.Haze.Veil) -> ImageLocalTone {
            var haze = ImageLocalTone.Haze(strength: simd_clamp(strength, 0, 1), air: air, veil: veil)
            haze.minimumTransmission = minimumTransmission
            return ImageLocalTone(haze: haze)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
