public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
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
        case nil: throw .renderFailed(nil)
        }
    }

    public static func response(of source: any MTLTexture, operators: [ImageConvolution], magnitude: Magnitude, gain: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([source], target)
        let bank = ImageConvolution.sharingWindow(operators)
        let weights = bank.flatMap(\.weights)
        try RenderingError.require(gain.isFinite && operators.dropFirst().allSatisfy { held in held.across == operators[0].across && held.down == operators[0].down }, .parameters)
        try RenderingError.require(weights.count <= Convolution.tapLimit, .capacity(weights.count, limit: Convolution.tapLimit))
        let strongest: UInt32 =
            switch magnitude {
            case .maximum: 1
            case .rootSumOfSquares: 0
            }
        return switch (bank.first, UInt32(exactly: bank.count)) {
        case (let first?, let count?):
            [
                try first.sweep(
                    weights: target.device.buffer(copying: weights.span), into: target, reading: source, function: "imaging_edge_response",
                    parameters: .value(imaging_edge_filters(window: first.window, count: count, strongest: strongest, gain: gain)))
            ]
        default: throw .unmet(.parameters)
        }
    }

    public static func lines(
        from edges: any MTLTexture, threshold: Float, ink: SIMD4<Float>, underlay: SIMD4<Float>, width: Float, into target: any MTLTexture, minimumOpacity: Float = 0,
        coverage: (any MTLTexture)? = nil, least: Float = 0, widthByStrength: Float = 0, strength: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let reads = coverage.map { [$0] } ?? []
        try RenderingError.requireMatchingExtent([edges, strength ?? edges], target)
        try RenderingError.requireDisjoint(reads, from: target)
        try RenderingError.require(width.isFinite && width >= 0 && least.isFinite && threshold.isFinite && (0...1).contains(minimumOpacity) && (0...1).contains(widthByStrength), .parameters)
        let sites = try ImageGPU.surface(target, format: .rgba16Unorm)
        let colors = try [ink, underlay].map { color throws(RenderingError) in try ImageContours.ink(color, on: target.device) }
        let record = imaging_outlines(
            pixels: .init(coverage: .init(), value: width, least: least), alignment: 0, near: 0, meters: 0, camera: .init(), wobble: 0, breaks: 0, spacing: 0, seed: 0, narrowing: widthByStrength,
            faded: 1 - minimumOpacity, reserved: 0)
        return [
            .plan(imaging_distance_transform(threshold: threshold, first: 0b0111).plan(of: edges, sites: sites)),
            ImageGPU.kernel(
                "imaging_outlines", into: target, reading: [sites, nil, colors[0], nil, nil, strength ?? edges, colors[1]], buffers: [.value(Pass.attach(record, [(\.pixels.coverage, coverage)]))],
                indirectReads: reads)
        ]
    }
}

public enum ImageContours: Sendable {
    fileprivate enum Slot: CaseIterable {
        case names
        case numbers
        case signedNumbers
        case normals
        case surface
    }

    public enum Mark: Sendable {
        case identity(any MTLTexture)
        case crease(normals: any MTLTexture, radians: Float)
        case silhouette(depth: any MTLTexture, orthographic: Bool, threshold: Float)

        fileprivate var guide: any MTLTexture {
            switch self {
            case .identity(let texture), .crease(let texture, _), .silhouette(let texture, _, _): texture
            }
        }

        fileprivate var slot: Slot {
            switch self {
            case .identity(let names):
                switch names.pixelFormat {
                case .r8Uint, .r16Uint, .r32Uint, .rg8Uint, .rg16Uint, .rg32Uint, .rgba8Uint, .rgb10a2Uint, .rgba16Uint, .rgba32Uint: .numbers
                case .r8Sint, .r16Sint, .r32Sint, .rg8Sint, .rg16Sint, .rg32Sint, .rgba8Sint, .rgba16Sint, .rgba32Sint: .signedNumbers
                default: .names
                }
            case .crease: .normals
            case .silhouette: .surface
            }
        }
    }

    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public var marks: [Mark]
        public var color: SIMD4<Float>
        public var width: imaging_outlines
        public var taper: ImageColorTable? = nil
        public var widthCoverage: (any MTLTexture)? = nil
    }

    public static func layers(_ strokes: [Stroke], depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([depth] + strokes.flatMap { stroke in stroke.marks.map(\.guide) }, target)
        try RenderingError.require(!strokes.isEmpty && strokes.allSatisfy { stroke in !stroke.marks.isEmpty }, .parameters)
        let bound = strokes.map { stroke in Self.sharingPasses(stroke.marks) }
        let most = bound.reduce(0) { count, passes in max(count, passes.count) }
        let marks = try (0..<min(2, most)).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let claims = try (0..<min(2, strokes.count)).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let sites = try ImageGPU.surface(target, format: .rgba16Unorm)
        let layers = try (0..<min(2, strokes.count - 1)).map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        let passes = try strokes.enumerated().map { index, stroke throws(RenderingError) in
            try RenderingError.require(
                stroke.width.pixels.value.isFinite && stroke.width.pixels.value >= 0 && stroke.width.pixels.least.isFinite && (-1...1).contains(stroke.width.alignment) && stroke.width.meters.isFinite
                    && stroke.width.meters >= 0 && (stroke.taper.map { taper in taper.texture.height == 1 } ?? true) && stroke.width.wobble.isFinite && stroke.width.wobble >= 0
                    && (0...1).contains(stroke.width.breaks) && ((stroke.width.wobble == 0 && stroke.width.breaks == 0) || (stroke.width.spacing.isFinite && stroke.width.spacing > 0)), .parameters)
            let markPasses = try bound[index].enumerated().map { place, guides throws(RenderingError) in
                try Self.mark(guides, depth: depth, prior: place == 0 ? nil : marks[(place - 1) % 2], into: marks[place % 2])
            }
            let mask = marks[(bound[index].count - 1) % 2]
            let claim = claims[index % 2]
            let light = try Self.ink(stroke.color, on: target.device)
            let width = Pass.attach(stroke.width, [(\.pixels.coverage, stroke.widthCoverage)])
            let result = index == strokes.count - 1 ? target : layers[index % 2]
            let reads = stroke.widthCoverage.map { [$0] } ?? []
            try RenderingError.requireDisjoint(reads, from: result)
            let previous = index == 0 ? nil : layers[(index - 1) % 2]
            let claimed = ImageGPU.kernel("imaging_outline_claim", into: claim, reading: [mask, index == 0 ? nil : claims[(index - 1) % 2]])
            let nearest = Pass.plan(imaging_distance_transform(first: 0b0001, second: 0b0010).plan(of: claim, sites: sites))
            let paint = ImageGPU.kernel("imaging_outlines", into: result, reading: [sites, claim, light, stroke.taper?.texture, previous], buffers: [.value(width)], indirectReads: reads)
            return markPasses + [claimed, nearest, paint]
        }
        return passes.flatMap(\.self)
    }

    private static func sharingPasses(_ marks: [Mark]) -> [[Mark]] {
        let turns = marks.indices.map { at in marks[..<at].count { earlier in earlier.slot == marks[at].slot } }
        return (0..<(turns.max().map { $0 + 1 } ?? 0)).map { turn in zip(marks, turns).filter { _, held in held == turn }.map(\.0) }
    }

    private static func mark(_ guides: [Mark], depth: any MTLTexture, prior: (any MTLTexture)?, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let isValid = guides.allSatisfy { mark in
            switch mark {
            case .identity: true
            case .crease(_, let radians): (0...Float.pi).contains(radians)
            case .silhouette(_, _, let threshold): threshold.isFinite && threshold >= 0
            }
        }
        try RenderingError.require(isValid, .parameters)
        let record = guides.reduce(imaging_outline_marks()) { record, mark in
            switch mark {
            case .identity: record
            case .crease(_, let radians): .init(crease: cos(radians), step: record.step, orthographic: record.orthographic)
            case .silhouette(_, let orthographic, let threshold): .init(crease: record.crease, step: threshold, orthographic: orthographic ? 1 : 0)
            }
        }
        let slots = Slot.allCases.map { slot in guides.first { mark in mark.slot == slot }?.guide }
        return ImageGPU.kernel("imaging_outline_marks", into: target, reading: [depth, prior] + slots, buffers: [.value(record)])
    }

    fileprivate static func ink(_ color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        try ImageGPU.table([color * SIMD4(color.w, color.w, color.w, 1)], on: device)
    }
}
