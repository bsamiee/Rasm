internal import Algorithms
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageExtremum: Equatable, Sendable {
    case row(radius: Float)
    case column(radius: Float)
    case square(radius: Float)
    case octagon(radius: Float)

    private var lines: [Extremum] {
        func line(_ radius: Float, _ across: Int32, _ down: Int32) -> Extremum { Extremum(radius: radius, across: across, down: down) }
        func eightSided(_ radius: Float, slant: Float) -> [Extremum] { [line(radius - 2 * slant, 1, 0), line(radius - 2 * slant, 0, 1), line(slant, 1, 1), line(slant, -1, 1)] }
        return switch self {
        case .row(let radius): [line(radius, 1, 0)]
        case .column(let radius): [line(radius, 0, 1)]
        case .square(let radius): [line(radius, 1, 0), line(radius, 0, 1)]
        case .octagon(let radius): eightSided(radius, slant: (radius * (1 - Float(0.5).squareRoot())).rounded(.towardZero))
        }
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { try Self.passes(lines, from: source, into: target) }

    fileprivate static func passes(_ lines: [Extremum], from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(lines.allSatisfy { $0.radius.isFinite && abs($0.radius) <= Float(max(target.width, target.height)) }, .parameters)
        let reaching = lines.filter { $0.radius != 0 }
        let drawn = reaching.isEmpty ? Array(lines.prefix(1)) : reaching
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.width, descriptor.height, descriptor.arrayLength) = (.type2DArray, .rgba32Float, source.width, source.height, 2)
        (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
        let runs = try target.device.texture(descriptor)
        let intermediate = drawn.dropLast()
        let held = try intermediate.prefix(2).map { _ throws(RenderingError) in try ImageGPU.surface(source) }
        let pictures = [source] + held.cycled().prefix(intermediate.count) + [target]
        return zip(pictures.adjacentPairs(), drawn).flatMap { planes, line in
            let sweeps = MTLSize(width: line.down == 0 ? 1 : source.width, height: line.down == 0 ? source.height : 1, depth: 2)
            return [
                ImageGPU.kernel("imaging_extremum_runs", into: runs, reading: [planes.0], buffers: [.value(line)], grid: .threads(sweeps)),
                ImageGPU.kernel("imaging_extremum", into: planes.1, reading: [planes.0, runs], buffers: [.value(line)])
            ]
        }
    }
}

@MemberwiseInit(.public) public struct ImageNoiseReduction: Sendable {
    public var luminance: Float = 1
    public var chroma: Float = 1
    public var levels: Int = 5
    public var profile: Noise_profile? = nil
    public var smoothShare: Float = 0.1
    public var clipping: Float = 0.95

    private static let cells = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 32, depth: 1))

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            luminance.isFinite && luminance >= 0 && chroma.isFinite && chroma >= 0 && (1...12).contains(levels) && smoothShare > 0 && smoothShare < 1 && clipping.isFinite
                && (profile.map { $0.shot > 0 && $0.read >= 0 } ?? true), .parameters)
        let record = Noise_reduction(noise: profile ?? .init(), measured: profile == nil ? 1 : 0, luminance: luminance, chroma: chroma)
        let measurement = Noise_measurement(share: smoothShare, clipping: clipping)
        let measured = try ImageGPU.surface(source, width: 1, height: 1)
        let measuring = profile == nil ? [ImageGPU.kernel("imaging_noise_measurement", into: measured, reading: [source], buffers: [.value(measurement)], grid: Self.cells)] : []
        let noisy = try ImageGPU.surface(source)
        let quiet = try quieted(noisy, levels, record, measurement)
        return measuring + [ImageGPU.kernel("imaging_noise_stabilized", into: noisy, reading: [source, measured], buffers: [.value(record)])] + quiet.passes + [
            ImageGPU.kernel("imaging_noise_restored", into: target, reading: [quiet.texture, measured, source], buffers: [.value(record)])
        ]
    }

    private func quieted(_ noisy: any MTLTexture, _ levels: Int, _ record: Noise_reduction, _ measurement: Noise_measurement) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let deviations = try ImageGPU.surface(noisy, width: 2, height: 1)
        let filtered = try ImageGPU.surface(noisy)
        let passes = [
            ImageGPU.kernel("imaging_noise_deviations", into: deviations, reading: [noisy], buffers: [.value(measurement)], grid: Self.cells),
            ImageGPU.kernel("imaging_noise_filtered", into: filtered, reading: [noisy, deviations], buffers: [.value(record)])
        ]
        let (width, height) = ((noisy.width - 1) / 2 + 1, (noisy.height - 1) / 2 + 1)
        switch levels {
        case 2... where width < noisy.width || height < noisy.height:
            let (below, replaced) = (try ImageGPU.surface(noisy, width: width, height: height), try ImageGPU.surface(noisy, width: width, height: height))
            let quieter = try quieted(below, levels - 1, record, measurement)
            let joined = try ImageGPU.surface(noisy)
            return (
                passes + [ImageGPU.kernel("imaging_noise_halved", into: below, reading: [noisy]), ImageGPU.kernel("imaging_noise_halved", into: replaced, reading: [filtered])] + quieter.passes + [
                    ImageGPU.kernel("imaging_noise_merged", into: joined, reading: [filtered, quieter.texture, replaced])
                ], joined
            )
        default: return (passes, filtered)
        }
    }
}

@MemberwiseInit(.public) public struct ImageRepair: Sendable {
    @MemberwiseInit(.public) public struct Donor: Sendable {
        public var picture: any MTLTexture
        public var evidence: Repair_evidence
        public var offset: SIMD2<Float> = .zero
        public var motion: (vectors: any MTLTexture, field: motion_field)? = nil
        public var seconds: Float = 1
    }

    public var donors: [Donor] = []
    public var stage: Repair_stage = .repair_stage_density
    public var black: Float = 0.002
    public var sampling: metal_sampling_code = .nearest

    public func passes(from source: any MTLTexture, marked holes: any MTLTexture, into target: any MTLTexture, evidence: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, holes], target, sampling: donors.flatMap { [$0.picture, $0.motion?.vectors].compactMap(\.self) })
        try evidence.map { share throws(RenderingError) in try ImageGPU.match([source, holes], share) }
        try RenderingError.require(
            donors.count <= Int(repair_most_donors) && black.isFinite && black > 0
                && donors.allSatisfy { $0.offset.x.isFinite && $0.offset.y.isFinite && $0.seconds.isFinite && ($0.motion.map { $0.field.span != 0 } ?? true) }, .parameters)
        switch donors.isEmpty {
        case true: return try filled(source, holes, before: nil, into: target, evidence)
        case false:
            var around = self
            around.donors = []
            let (given, open) = (try ImageGPU.surface(source), try ImageGPU.surface(source, format: .rgba16Float))
            return try filled(source, holes, before: nil, into: given, open) + around.filled(given, open, before: open, into: target, evidence)
        }
    }

    private var record: Imaging_repair {
        let rows = donors.map { donor in Repair_donor(motion: donor.motion?.field ?? .init(), seconds: donor.seconds, offset: donor.offset, evidence: donor.evidence) }
        return Imaging_repair(stage: stage, black: black, sampling: sampling, donors: UInt32(rows.count), donor: (rows.first ?? .init(), rows.dropFirst().first ?? .init()))
    }

    private func filled(
        _ source: any MTLTexture, _ holes: any MTLTexture, before: (any MTLTexture)?, into target: any MTLTexture, _ evidence: (any MTLTexture)?
    ) throws(RenderingError) -> [Pass] {
        let settings = Pass.Argument.value(record)
        let slots = 0..<Int(repair_most_donors)
        let pictures = slots.map { donors.indices.contains($0) ? donors[$0].picture : nil } + slots.map { donors.indices.contains($0) ? donors[$0].motion?.vectors : nil }
        let count = Int.bitWidth - (max(target.width, target.height) - 1).leadingZeroBitCount
        func plane(_ level: Int) throws(RenderingError) -> any MTLTexture { try ImageGPU.surface(source, width: 1 + (source.width - 1) >> level, height: 1 + (source.height - 1) >> level) }
        let levels = try (0...count).map(plane)
        let joined = chain(try (0..<count).map(plane), levels.suffix(1))
        let reductions = levels.adjacentPairs().map { finer, coarse in ImageGPU.kernel("imaging_spread_reduced", into: coarse, reading: [finer]) }
        let joins = zip(levels.dropLast().reversed(), joined.adjacentPairs().reversed()).map { level, pair in ImageGPU.kernel("imaging_spread_joined", into: pair.0, reading: [level, pair.1]) }
        return [ImageGPU.kernel("imaging_repair_differences", into: levels[0], reading: [source, holes] + pictures, buffers: [settings])] + reductions + joins + [
            Pass("imaging_repaired", bindings: Pass.bindings([target, evidence, source, holes] + pictures + [joined.first, before], buffers: [settings]), library: .rendering)
        ]
    }
}

@MemberwiseInit(.public) public struct ImageDefectRepair: Sendable {
    public enum Bounds: Sendable {
        case frames(previous: any MTLTexture, next: any MTLTexture)
        case small(radius: Float)
    }

    public var bounds: Bounds
    public var search: Defect_search
    public var growth: Float = 1
    public var repair: ImageRepair = ImageRepair()

    public func passes(from source: any MTLTexture, into target: any MTLTexture, evidence: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        let weights = [search.threshold, search.softness, search.isolation, search.reach]
        try RenderingError.require(weights.allSatisfy { $0.isFinite && $0 >= 0 } && [search.dark, search.bright].allSatisfy { (0...1).contains($0) }, .parameters)
        let (found, grown) = (try ImageGPU.surface(source, format: .rgba16Float), try ImageGPU.surface(source, format: .rgba16Float))
        func marked(_ previous: any MTLTexture, _ next: any MTLTexture) throws(RenderingError) -> [Pass] {
            [ImageGPU.kernel("imaging_defects_found", into: found, reading: [source, previous, next], buffers: [.value(search)])]
                + (try ImageExtremum.square(radius: growth).passes(from: found, into: grown))
        }
        switch bounds {
        case .frames(let previous, let next):
            try ImageGPU.match([source, previous, next], target)
            var frames = repair
            frames.donors = repair.donors.isEmpty ? [previous, next].map { .init(picture: $0, evidence: .repair_evidence_recorded) } : repair.donors
            return try marked(previous, next) + frames.passes(from: source, marked: grown, into: target, evidence: evidence)
        case .small(let radius):
            try ImageGPU.match([source], target)
            let still = try ImageGPU.surface(source)
            let opened = [radius, -2 * radius, radius].flatMap { [Extremum(radius: $0, across: 1, down: 0), Extremum(radius: $0, across: 0, down: 1)] }
            return try ImageExtremum.passes(opened, from: source, into: still) + marked(still, still) + repair.passes(from: source, marked: grown, into: target, evidence: evidence)
        }
    }
}

@MemberwiseInit(.public) public struct ImageForeground: Sendable {
    public var smoothness: Float = 5e-3
    public var edgeWeight: Float = 1
    public var sweeps: Int = 1

    public func passes(from source: any MTLTexture, matte: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [matte])
        try RenderingError.require(matte.width == target.width && matte.height == target.height, .matchingExtent)
        try RenderingError.require(smoothness.isFinite && smoothness > 0 && edgeWeight.isFinite && edgeWeight >= 0 && (1...64).contains(sweeps), .parameters)
        let count = Int.bitWidth - max(target.width, target.height).leadingZeroBitCount
        let planes = try (0..<count).reversed().map { level throws(RenderingError) in
            let (width, height) = (max(1, target.width >> level), max(1, target.height >> level))
            let iterations = level > 5 ? 3 * sweeps : sweeps
            let pairs = try (0..<min(iterations, 2)).map { _ throws(RenderingError) in
                (front: try ImageGPU.surface(source, width: width, height: height), back: try ImageGPU.surface(source, width: width, height: height))
            }
            return pairs.cycled().prefix(iterations)
        }.flatMap(\.self)
        let estimates = chain(CollectionOfOne((front: source, back: source)), planes).adjacentPairs().enumerated().map { index, pair in
            ImageGPU.kernel(
                "imaging_foreground_estimate", into: pair.1.front, alsoWriting: [pair.1.back], reading: [source, matte, pair.0.front, pair.0.back],
                buffers: [.value(Foreground_estimate(smoothness: smoothness, edge_weight: edgeWeight, refined: index > 0 ? 1 : 0))])
        }
        return estimates + [ImageGPU.kernel("imaging_foreground_matted", into: target, reading: [planes.last?.front, matte])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Fringe_removal: SingleImageKernel {
    public static let function = "imaging_fringes_removed"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(radius.isFinite && radius > 0 && contrast.isFinite && contrast > 0 && (0...1).contains(amount) && hue.isFinite && width > 0 && width <= 0.5, .parameters)
    }
}

extension Flicker_removal: ImageKernel {
    public static let function = "imaging_flicker_removed"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require((0...1).contains(amount) && limit.isFinite && limit >= 0, .parameters) }

    public func passes(from source: any MTLTexture, levels: any MTLTexture, steady: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source], sampling: [levels, steady])]
    }
}
