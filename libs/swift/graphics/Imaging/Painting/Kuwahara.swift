public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageKuwahara: Sendable {
    public var radius: Float
    public var uniformity: Float = 2
    public var sharpness: Float = 8
    public var eccentricity: Float = 1
    public var coverage: (any MTLTexture)? = nil
    public var least: Float = 0
    public var regions: (any MTLTexture)? = nil
    public var impasto: Float = 0
    public var finish: Kuwahara_finish_parameters = .init()

    public static func sectors(
        radius: Float, uniformity: Float, sharpness: Float, eccentricity: Float, coverage: (any MTLTexture)? = nil, least: Float = 0, impasto: Float = 0, finish: Kuwahara_finish_parameters = .init()
    ) -> Self { Self(radius: radius, uniformity: uniformity, sharpness: sharpness, eccentricity: eccentricity, coverage: coverage, least: least, impasto: impasto, finish: finish) }

    public static func flat(radius: Float, coverage: (any MTLTexture)? = nil, least: Float = 0, finish: Kuwahara_finish_parameters = .init()) -> Self {
        Self(radius: radius, uniformity: 0, sharpness: 16, eccentricity: 0, coverage: coverage, least: least, finish: finish)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source] + [regions].compactMap(\.self), target)
        let reads = [coverage].compactMap(\.self)
        try ImageGPU.requireDisjoint(reads, from: target)
        let stretch = 1 + eccentricity
        let peak = coverage == nil ? radius : max(radius, abs(radius * least))
        try RenderingError.require(
            radius.isFinite && radius >= 0 && least.isFinite && sharpness.isFinite && sharpness >= 0 && stretch.isFinite && stretch > 0
                && peak * max(stretch, 1 / stretch) <= Float(target.device.maximumTexture2DExtent) && impasto.isFinite && impasto >= 0 && finish.isValid, .parameters)
        let halvings = coverage == nil && regions == nil ? ImageConvolution.halvings(for: Double(peak) / 2, in: source) : 0
        let reduced: (passes: [Pass], texture: any MTLTexture) = halvings > 0 ? try ImagePyramid.level(halvings, of: source, reduction: .average, format: .rgba32Float) : ([], source)
        let picture = reduced.texture
        let ratio = Float(min(picture.width, picture.height)) / Float(min(source.width, source.height))
        let isDirect = halvings == 0 && impasto == 0
        let tensor = try ImageGPU.surface(picture)
        let structure = try [ImageGPU.kernel("imaging_structure_tensor", into: tensor, reading: [picture])] + ImageConvolution.smooth(Double(uniformity * ratio), in: tensor)
        let settings = ImageGPU.attach(
            Kuwahara_sectors_parameters(radius: .init(coverage: .init(), value: radius * ratio, least: least), sharpness: sharpness, eccentricity: eccentricity, finish: isDirect ? finish : .init()),
            [(\.radius.coverage, coverage)])
        let paint = isDirect ? target : try ImageGPU.surface(picture)
        let isLabeled = regions.map { [.r8Uint, .r16Uint, .r32Uint].contains($0.pixelFormat) } ?? false
        let painted = Pass(
            "kuwahara_sectors",
            bindings: Pass.bindings(
                [paint, picture, tensor] + [regions].compactMap(\.self), buffers: [.value(settings, accesses: reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) })]),
            library: .rendering, constants: [Int(region_constant_numbers): .uint32(regions == nil || isLabeled ? 0 : 1), Int(region_constant_labels): .uint32(isLabeled ? 1 : 0)])
        let strokes = Brush_resolve_parameters(finish: finish, impasto: impasto, length: 2 * peak, bristle: max(1, peak / 4))
        let resolved = isDirect ? [] : [ImageGPU.kernel("brush_resolve", into: target, reading: [source, paint, tensor], buffers: [.value(strokes)])]
        return reduced.passes + structure + [painted] + resolved
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Kuwahara_finish_parameters {
    fileprivate var isValid: Bool {
        (0...1).contains(hold) && low >= 0 && high >= low && high.isFinite && relief >= 0 && relief.isFinite && pitch.isFinite && pitch >= 0
            && (relief == 0
                || (pitch > 0 && weave.rotation.isFinite && weave.pitch_ratio > 0 && (pitch * weave.pitch_ratio).isFinite && (0...1).contains(weave.raised_yarn)
                    && (0...1).contains(weave.recessed_yarn) && (0...1).contains(weave.slub) && (0...1).contains(weave.tooth)))
    }
}
