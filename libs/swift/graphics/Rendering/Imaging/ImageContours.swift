public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImageEdges: Sendable {
    public enum Magnitude: Sendable {
        case maximum
        case rootSumOfSquares
    }

    public static func canny(
        _ source: CIImage, thresholds: ClosedRange<Float> = 0.05...0.1, sigma: Float? = nil, hysteresisPasses: Int? = nil, perceptual: Bool = false
    ) throws(RenderingError) -> CIImage {
        try RenderingError.require(
            thresholds.lowerBound >= 0 && thresholds.upperBound <= 1 && (sigma.map { $0.isFinite && $0 >= 0 } ?? true) && (hysteresisPasses.map { $0 >= 0 } ?? true), .parameters)
        let filter = CIFilter.cannyEdgeDetector()
        filter.inputImage = source
        filter.thresholdLow = thresholds.lowerBound
        filter.thresholdHigh = thresholds.upperBound
        filter.perceptual = perceptual
        filter.gaussianSigma = sigma ?? filter.gaussianSigma
        filter.hysteresisPasses = hysteresisPasses ?? filter.hysteresisPasses
        return switch filter.outputImage {
        case let contours?: contours.cropped(to: source.extent)
        case nil: throw .init(.renderFailed(nil))
        }
    }

    public static func response(of source: any MTLTexture, operators: [ImageConvolution], magnitude: Magnitude, gain: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source], target)
        try RenderingError.require(!operators.isEmpty && gain.isFinite, .parameters)
        try ImageGPU.requireWork(operators.reduce(0) { $0 + $1.weights.count }, into: target)
        let strongest: UInt32 =
            switch magnitude {
            case .maximum: 1
            case .rootSumOfSquares: 0
            }
        let resolved = EdgeResponseParameters(strongest: strongest, gain: gain)
        switch (operators.first, UInt32(exactly: operators.count)) {
        case (let first?, let count?) where first.tile != nil && operators.count <= ConvolutionEdgeParameters.filterLimit && operators.dropFirst().allSatisfy(first.sharesWindow):
            let record = ConvolutionEdgeParameters(window: first.window, response: resolved, count: count)
            let weights = try target.device.buffer(copying: operators.flatMap(\.weights).span)
            return [try first.sweep(weights: weights, into: target, reading: source, function: "convolution_edges", parameters: .value(record))]
        default:
            let response = try ImageGPU.surface(target)
            let totals = try [ImageGPU.surface(target), ImageGPU.surface(target)]
            let stages = try operators.enumerated().map { index, operation throws(RenderingError) in
                let record = EdgeFoldParameters(strongest: strongest, first: index == 0 ? 1 : 0)
                let prior = index == 0 ? response : totals[(index - 1) % 2]
                return [try operation.pass(from: source, into: response), ImageGPU.kernel("edge_fold", into: totals[index % 2], reading: [response, prior], buffers: [.value(record)])]
            }
            return stages.flatMap(\.self) + [ImageGPU.kernel("edge_response", into: target, reading: [totals[(stages.count - 1) % 2]], buffers: [.value(resolved)])]
        }
    }

    public static func lines(
        from edges: any MTLTexture, threshold: Float, ink: SIMD4<Float>, underlay: SIMD4<Float>, width: Float, into target: any MTLTexture, minimumOpacity: Float = 0,
        coverage: (any MTLTexture)? = nil, least: Float = 0, widthByStrength: Float = 0, strength: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.requireMatchingExtent([edges, strength ?? edges], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        try RenderingError.require(width.isFinite && width >= 0 && least.isFinite && threshold.isFinite && (0...1).contains(minimumOpacity) && (0...1).contains(widthByStrength), .parameters)
        let labels = try [ImageGPU.surface(target, format: .rgba16Unorm), ImageGPU.surface(target, format: .rgba16Unorm)]
        let colors = try [ink, underlay].map { color throws(RenderingError) in try ImageContours.ink(color, on: target.device) }
        let flood = ImageContours.flood(labels, reach: 0.5 * (width * max(1, abs(least)) + 1))
        let parameters = ImageGPU.attach(
            LineParameters(width: .init(coverage: .init(), value: width, least: least), floor: minimumOpacity, widthByStrength: widthByStrength), [(\.width.coverage, coverage)])
        return [ImageContours.seeds(from: edges, into: labels[0], threshold: threshold, first: 0b0111)] + flood.passes + [
            ImageGPU.kernel("lines", into: target, reading: [flood.labels, strength ?? edges] + colors, buffers: [.value(parameters)], indirectReads: reads)
        ]
    }
}

public enum ImageContours: Sendable {
    public enum Mark: Sendable {
        case identity(any MTLTexture)
        case crease(normals: any MTLTexture, radians: Float)
        case silhouette(depth: any MTLTexture, orthographic: Bool, threshold: Float)

        fileprivate var guide: any MTLTexture {
            switch self {
            case .identity(let texture), .crease(let texture, _), .silhouette(let texture, _, _): texture
            }
        }
    }

    public struct Stroke: Sendable {
        public var marks: [Mark]
        public var color: SIMD4<Float>
        public var width: OutlineParameters
        public var taper: ImageColorTable?
        public var widthCoverage: (any MTLTexture)?

        public init(marks: [Mark], color: SIMD4<Float>, width: OutlineParameters, taper: ImageColorTable? = nil, widthCoverage: (any MTLTexture)? = nil) {
            self.marks = marks
            self.color = color
            self.width = width
            self.taper = taper
            self.widthCoverage = widthCoverage
        }
    }

    public static func layers(_ strokes: [Stroke], depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([depth] + strokes.flatMap { stroke in stroke.marks.map(\.guide) }, target)
        try RenderingError.require(!strokes.isEmpty && strokes.allSatisfy { stroke in !stroke.marks.isEmpty }, .parameters)
        let most = strokes.reduce(0) { count, stroke in max(count, stroke.marks.count) }
        let marks = try (0..<min(2, most)).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let claims = try (0..<min(2, strokes.count)).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let labels = try [ImageGPU.surface(target, format: .rgba16Unorm), ImageGPU.surface(target, format: .rgba16Unorm)]
        let layers = try (0..<min(2, strokes.count - 1)).map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        let passes = try strokes.enumerated().map { index, stroke throws(RenderingError) in
            try RenderingError.require(
                stroke.width.pixels.value.isFinite && stroke.width.pixels.value >= 0 && stroke.width.pixels.least.isFinite && (-1...1).contains(stroke.width.alignment)
                    && (stroke.width.hasWorldWidth == 0 || stroke.width.meters > 0) && (stroke.taper.map { taper in taper.texture.height == 1 } ?? true) && stroke.width.wobble.isFinite
                    && stroke.width.wobble >= 0 && (0...1).contains(stroke.width.breaks)
                    && ((stroke.width.wobble == 0 && stroke.width.breaks == 0) || (stroke.width.spacing.isFinite && stroke.width.spacing > 0)), .parameters)
            let markPasses = try stroke.marks.enumerated().map { markIndex, mark throws(RenderingError) in
                let prior = markIndex == 0 ? depth : marks[(markIndex - 1) % 2]
                return try Self.mark(mark, depth: depth, prior: prior, into: marks[markIndex % 2], first: markIndex == 0)
            }
            let mask = marks[(stroke.marks.count - 1) % 2]
            let claim = claims[index % 2]
            let prior = index == 0 ? mask : claims[(index - 1) % 2]
            let light = try Self.ink(stroke.color, on: target.device)
            var width = ImageGPU.attach(stroke.width, [(\.pixels.coverage, stroke.widthCoverage)])
            width.first = index == 0 ? 1 : 0
            width.hasTaper = stroke.taper == nil ? 0 : 1
            let widest = width.pixels.value * max(1, abs(width.pixels.least))
            let reach = stroke.taper == nil ? 0.5 * (1 + abs(width.alignment)) * widest + width.wobble + 1 : .infinity
            let flood = Self.flood(labels, reach: reach)
            let result = index == strokes.count - 1 ? target : layers[index % 2]
            let reads = stroke.widthCoverage.map { [$0] } ?? []
            try ImageGPU.requireDisjoint(reads, from: result)
            let previous = index == 0 ? light : layers[(index - 1) % 2]
            let preparation = [
                ImageGPU.kernel("outline_claim", into: claim, reading: [mask, prior], buffers: [.value(OutlineClaim(first: width.first))]),
                Self.seeds(from: claim, into: labels[0], threshold: 0, first: 0b0001, second: 0b0010)
            ]
            let paint = ImageGPU.kernel("outlines", into: result, reading: [flood.labels, claim, light, stroke.taper?.texture ?? light, previous], buffers: [.value(width)], indirectReads: reads)
            return markPasses + preparation + flood.passes + [paint]
        }
        return passes.flatMap(\.self)
    }

    private static func mark(_ mark: Mark, depth: any MTLTexture, prior: any MTLTexture, into target: any MTLTexture, first: Bool) throws(RenderingError) -> Pass {
        let beginning: UInt32 = first ? 1 : 0
        switch mark {
        case .identity(let ids):
            let shader =
                switch ids.pixelFormat {
                case .r8Uint, .r16Uint, .r32Uint, .rg8Uint, .rg16Uint, .rg32Uint, .rgba8Uint, .rgb10a2Uint, .rgba16Uint, .rgba32Uint: "outlines_uint_identity"
                case .r8Sint, .r16Sint, .r32Sint, .rg8Sint, .rg16Sint, .rg32Sint, .rgba8Sint, .rgba16Sint, .rgba32Sint: "outlines_int_identity"
                default: "outlines_identity"
                }
            return ImageGPU.kernel(shader, into: target, reading: [ids, depth, prior], buffers: [.value(IdentityOutlineParameters(first: beginning))])
        case .crease(let normals, let radians):
            try RenderingError.require((0...Float.pi).contains(radians), .parameters)
            return ImageGPU.kernel("outlines_crease", into: target, reading: [normals, depth, prior], buffers: [.value(CreaseOutlineParameters(first: beginning, cosine: cos(radians)))])
        case .silhouette(let depthGuide, let orthographic, let threshold):
            try RenderingError.require(threshold.isFinite && threshold >= 0, .parameters)
            let record = SilhouetteOutlineParameters(first: beginning, stepSquared: threshold * threshold, orthographic: orthographic ? 1 : 0)
            return ImageGPU.kernel("outlines_silhouette", into: target, reading: [depthGuide, depth, prior], buffers: [.value(record)])
        }
    }

    fileprivate static func ink(_ color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        try ImageGPU.table([color * SIMD4(color.w, color.w, color.w, 1)], on: device)
    }

    fileprivate static func seeds(from mask: any MTLTexture, into labels: any MTLTexture, threshold: Float, first: UInt32, second: UInt32 = 0) -> Pass {
        ImageGPU.kernel("flood_seeds", into: labels, reading: [mask], buffers: [.value(FloodSeedParameters(threshold: threshold, first: first, second: second, complement: 0))])
    }

    fileprivate static func flood(_ labels: [any MTLTexture], reach: Float) -> (labels: any MTLTexture, passes: [Pass]) {
        let extent = Int(min(ceil(reach), Float(max(labels[0].width, labels[0].height))))
        let levels = Int.bitWidth - max(0, extent - 1).leadingZeroBitCount
        let steps = levels == 0 ? [] : (0..<levels).reversed().map { Int32(1 << $0) } + [1]
        let passes = steps.enumerated().map { index, step in
            ImageGPU.kernel("jump_flood", into: labels[(index + 1) % 2], reading: [labels[index % 2]], buffers: [.value(JumpFloodParameters(step: step))])
        }
        return (labels[steps.count % 2], passes)
    }
}
