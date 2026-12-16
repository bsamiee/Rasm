internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageEdges: Sendable {
    public enum Magnitude: Sendable {
        case maximum
        case rootSumOfSquares
    }

    public static func response(of source: any MTLTexture, operators: [ImageConvolution], magnitude: Magnitude, gain: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source], target)
        try RenderingError.require(!operators.isEmpty && gain.isFinite, .parameters)
        let strongest: UInt32 =
            switch magnitude {
            case .maximum: 1
            case .rootSumOfSquares: 0
            }
        let resolved = EdgeResponseParameters(strongest: strongest, gain: gain)
        switch (operators.first, UInt32(exactly: operators.count)) {
        case (let first?, let count?) where first.fitsTile && operators.dropFirst().allSatisfy(first.sharesWindow):
            let record = ConvolutionEdgeParameters(window: first.window, response: resolved, count: count)
            return [try ImageConvolution.sweep("convolution_edges_tiled", record, weights: operators.flatMap(\.weights), tiled: true, from: source, into: target)]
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
        coverage: (any MTLTexture)? = nil, least: Float = 0
    ) throws(RenderingError) -> [Pass] {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.requireMatchingExtent([edges], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        try RenderingError.require(width.isFinite && width >= 0 && least.isFinite && threshold.isFinite && (0...1).contains(minimumOpacity), .parameters)
        let seeds = try ImageGPU.surface(target, format: .rg8Unorm)
        let labels = try [ImageGPU.surface(target), ImageGPU.surface(target)]
        let distance = try ImageGPU.surface(target, format: .r32Float)
        let colors = try [ImageGPU.table([ink], on: target.device), ImageGPU.table([underlay], on: target.device)]
        let flood = ImageContours.flood(labels)
        let parameters = ImageGPU.attach(LineParameters(width: VaryingParameters(coverage: .init(), value: width, least: least), floor: minimumOpacity, pad: 0), [(\.width.coverage, coverage)])
        return [
            ImageGPU.kernel("edge_seeds", into: seeds, reading: [edges], buffers: [.value(EdgeSeedParameters(threshold: threshold))]),
            ImageGPU.kernel("outline_seeds", into: labels[0], reading: [seeds])
        ] + flood.passes + [
            ImageGPU.kernel("image_seed_distance", into: distance, reading: [flood.labels]),
            ImageGPU.kernel("lines", into: target, reading: [distance] + colors, buffers: [.value(parameters)], indirectReads: reads)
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
        let marks = try [ImageGPU.surface(target), ImageGPU.surface(target)]
        let claims = try [ImageGPU.surface(target), ImageGPU.surface(target)]
        let labels = try [ImageGPU.surface(target), ImageGPU.surface(target)]
        let layers = try [ImageGPU.surface(target, format: .rgba16Float), ImageGPU.surface(target, format: .rgba16Float)]
        let flood = flood(labels)
        let passes = try strokes.enumerated().map { index, stroke throws(RenderingError) in
            try RenderingError.require(
                stroke.width.pixels.value.isFinite && stroke.width.pixels.value >= 0 && stroke.width.pixels.least.isFinite && (-1...1).contains(stroke.width.alignment)
                    && (stroke.width.hasWorldWidth == 0 || stroke.width.meters > 0) && (stroke.taper.map { taper in taper.texture.height == 1 } ?? true), .parameters)
            let markPasses = try stroke.marks.enumerated().map { markIndex, mark throws(RenderingError) in
                let prior = markIndex == 0 ? depth : marks[(markIndex - 1) % 2]
                return try Self.mark(mark, depth: depth, prior: prior, into: marks[markIndex % 2], first: markIndex == 0)
            }
            let mask = marks[(stroke.marks.count - 1) % 2]
            let claim = claims[index % 2]
            let prior = index == 0 ? mask : claims[(index - 1) % 2]
            let light = try ImageGPU.table([stroke.color], on: target.device)
            var width = ImageGPU.attach(stroke.width, [(\.pixels.coverage, stroke.widthCoverage)])
            width.first = index == 0 ? 1 : 0
            width.hasTaper = stroke.taper == nil ? 0 : 1
            let result = index == strokes.count - 1 ? target : layers[index % 2]
            let reads = stroke.widthCoverage.map { [$0] } ?? []
            try ImageGPU.requireDisjoint(reads, from: result)
            let previous = index == 0 ? light : layers[(index - 1) % 2]
            let preparation = [
                ImageGPU.kernel("outline_claim", into: claim, reading: [mask, prior], buffers: [.value(OutlineClaim(first: width.first))]),
                ImageGPU.kernel("outline_seeds", into: labels[0], reading: [claim])
            ]
            let paint = ImageGPU.kernel("outlines", into: result, reading: [flood.labels, claim, light, stroke.taper?.texture ?? light, previous], buffers: [.value(width)], indirectReads: reads)
            return markPasses + preparation + flood.passes + [paint]
        }
        return passes.flatMap(\.self)
    }

    fileprivate static func flood(_ labels: [any MTLTexture]) -> (labels: any MTLTexture, passes: [Pass]) {
        let extent = max(labels[0].width, labels[0].height)
        let levels = Int.bitWidth - (extent - 1).leadingZeroBitCount
        let steps = (0..<levels).reversed().map { Int32(1 << $0) } + [1]
        let passes = steps.enumerated().map { index, step in
            ImageGPU.kernel("jump_flood", into: labels[(index + 1) % 2], reading: [labels[index % 2]], buffers: [.value(JumpFloodParameters(step: step))])
        }
        return (labels[steps.count % 2], passes)
    }

    private static func mark(_ mark: Mark, depth: any MTLTexture, prior: any MTLTexture, into target: any MTLTexture, first: Bool) throws(RenderingError) -> Pass {
        let beginning: UInt32 = first ? 1 : 0
        switch mark {
        case .identity(let ids): return ImageGPU.kernel("outlines_identity", into: target, reading: [ids, depth, prior], buffers: [.value(IdentityOutlineParameters(first: beginning))])
        case .crease(let normals, let radians):
            try RenderingError.require((0...Float.pi).contains(radians), .parameters)
            return ImageGPU.kernel("outlines_crease", into: target, reading: [normals, depth, prior], buffers: [.value(CreaseOutlineParameters(first: beginning, cosine: cos(radians)))])
        case .silhouette(let depthGuide, let orthographic, let threshold):
            try RenderingError.require(threshold.isFinite && threshold >= 0, .parameters)
            let record = SilhouetteOutlineParameters(first: beginning, stepSquared: threshold * threshold, orthographic: orthographic ? 1 : 0)
            return ImageGPU.kernel("outlines_silhouette", into: target, reading: [depthGuide, depth, prior], buffers: [.value(record), ImageGPU.origin])
        }
    }
}
