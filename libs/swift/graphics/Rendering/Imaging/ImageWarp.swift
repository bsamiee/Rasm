internal import Algorithms
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageWarp: Sendable {
    public enum Displacement: Sendable {
        case twirl(TwirlParameters)
        case bulge(BulgeParameters)
        case wave(WaveParameters)
        case turbulence(TurbulenceParameters)
        case kaleidoscope(KaleidoscopeParameters)
        case poles(Poles)
        case brush(BrushStroke)
        case edgeCurl(EdgeCurl)

        fileprivate var payload: (DisplacementKind, ImageRecord) {
            switch self {
            case .twirl(let record): (.twirl, ImageRecord(record))
            case .bulge(let record): (.bulge, ImageRecord(record))
            case .wave(let record): (.wave, ImageRecord(record))
            case .turbulence(let record): (.turbulence, ImageRecord(record))
            case .kaleidoscope(let record): (.kaleidoscope, ImageRecord(record))
            case .poles(let record): (.poles, ImageRecord(record))
            case .brush(let record): (.brush, ImageRecord(record))
            case .edgeCurl(let record): (.edgeCurl, ImageRecord(record))
            }
        }
    }

    public enum Coordinates: Sendable {
        case identity
        case image(any MTLTexture)
        case offsets(any MTLTexture, gain: PackedFloat4x4)
        case gradient(slopes: any MTLTexture, offsets: (any MTLTexture)? = nil, gain: PackedFloat3x2, light: (any MTLTexture)? = nil, refraction: Float = 1, dispersion: Float = 0)
        case planar(PackedFloat4x4)
        case reprojection(output: ProjectionParameters, input: ProjectionParameters, rotation: SIMD4<Float>, outputWindow: (any MTLTexture)? = nil, inputWindow: (any MTLTexture)? = nil)
        case displacement(center: SIMD2<Float>, Displacement)
        case polar(center: SIMD2<Float>, inverse: Bool, feather: Float = 0)
        case grid(points: any MTLTexture)
        case shake(time: Float, pose: PoseShakeParameters, motion: PackedFloat3x2, placement: PackedFloat3x2)

        fileprivate var isTurbulent: Bool {
            switch self {
            case .displacement(_, .turbulence): true
            default: false
            }
        }

        fileprivate var needsWindow: Bool {
            switch self {
            case .reprojection(let output, let input, _, _, _): output.kind == .fitted || input.kind == .fitted
            default: false
            }
        }
    }

    public struct Map: Sendable {
        public var coordinates: Coordinates
        public var sampling: TextureSampling
        public var across: TextureWrapMode
        public var down: TextureWrapMode
        public var reach: Int32

        public init(_ coordinates: Coordinates, sampling: TextureSampling = .linear, across: TextureWrapMode = .clamp, down: TextureWrapMode = .clamp, reach: Int32 = 3) {
            self.coordinates = coordinates
            self.sampling = sampling
            self.across = across
            self.down = down
            self.reach = reach
        }

        fileprivate var readsOnce: Bool {
            switch coordinates {
            case .gradient(_, _, _, let light, _, let dispersion): light == nil && dispersion == 0
            case .polar(_, let inverse, let feather): !inverse || feather <= 0
            default: true
            }
        }

        fileprivate func encode(pose: (any MTLTexture)? = nil) throws(RenderingError) -> ImageRecord {
            try RenderingError.require(reach > 0, .parameters)
            let map = { (kind: CoordinateMapKind) in CoordinateMapParameters(kind: kind, sampling: sampling, across: across, down: down, reach: reach) }
            switch coordinates {
            case .identity: return ImageRecord(map(.composed))
            case .image(let coordinates): return ImageRecord(STMapInputParameters(map: map(.stMap), coordinates: .init()), attaching: [(\.coordinates, coordinates)])
            case .offsets(let plane, let gain): return ImageRecord(OffsetMapParameters(map: map(.offsets), plane: .init(), gain: gain), attaching: [(\.plane, plane)])
            case .gradient(let slopes, let plane, let gain, let light, let refraction, let dispersion):
                try RenderingError.require(refraction.isFinite && dispersion.isFinite, .parameters)
                return ImageRecord(
                    GradientMapParameters(map: map(.gradient), slopes: .init(), gain: gain, plane: .init(), light: .init(), refraction: refraction, dispersion: dispersion),
                    attaching: [(\.slopes, slopes), (\.plane, plane), (\.light, light)])
            case .planar(let homography): return ImageRecord(PlanarMapParameters(map: map(.planar), homography: homography))
            case .reprojection(let output, let input, let rotation, let outputWindow, let inputWindow):
                try RenderingError.require((output.kind != .fitted || outputWindow != nil) && (input.kind != .fitted || inputWindow != nil), .parameters)
                return ImageRecord(
                    ReprojectionMapParameters(map: map(.reprojection), output: output, input: input, turn: rotation, outputWindow: .init(), inputWindow: .init()),
                    attaching: [(\.outputWindow, outputWindow), (\.inputWindow, inputWindow)])
            case .displacement(_, .wave(let wave)) where wave.count > 64: throw .unmet(.capacity(Int(wave.count), limit: 64))
            case .displacement(let center, let displacement):
                let (kind, payload) = displacement.payload
                return ImageRecord(DisplacementMapParameters(map: map(.displacement), center: center, field: kind), followedBy: [payload])
            case .polar(let center, let inverse, let feather): return ImageRecord(PolarMapParameters(map: map(.polar), inverse: inverse ? 1 : 0, center: center, feather: feather))
            case .grid(let points): return ImageRecord(GridMapParameters(map: map(.grid), points: .init()), attaching: [(\.points, points)])
            case .shake(let time, let shake, let motion, let placement):
                switch pose {
                case let texel?: return ImageRecord(PosedMapParameters(map: map(.posed), pose: .init(), motion: motion, placed: placement), attaching: [(\.pose, texel)])
                case nil: return ImageRecord(ShakeMapParameters(map: map(.shaken), shake: shake, time: time, motion: motion, placed: placement))
                }
            }
        }
    }

    public struct Sample: Sendable {
        public var maps: [Map]
        public var gains: SIMD4<Float>

        public init(_ maps: [Map], gains: SIMD4<Float> = .one) {
            self.maps = maps
            self.gains = gains
        }

        private var axis: Int { maps.last.map { $0.sampling == .nearest ? 1 : min(2 * Int($0.reach) + 1, WarpParameters.axisLimit) } ?? 0 }

        fileprivate var reads: Int { 5 * maps.count + axis * axis }

        fileprivate var isGrouped: Bool { maps.count <= WarpParameters.groupMaps && axis <= WarpParameters.groupAxis && maps.last?.readsOnce == true }
    }

    public let samples: [Sample]
    public let share: Float
    public let leastShare: Float
    public let shareCoverage: (any MTLTexture)?

    public init(_ samples: [Sample], share: Float = 1, leastShare: Float = 0, shareCoverage: (any MTLTexture)? = nil) {
        self.samples = samples
        self.share = share
        self.leastShare = leastShare
        self.shareCoverage = shareCoverage
    }

    public init(_ maps: [Map], share: Float = 1, leastShare: Float = 0, shareCoverage: (any MTLTexture)? = nil) {
        self.init([Sample(maps)], share: share, leastShare: leastShare, shareCoverage: shareCoverage)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(1...WarpParameters.sampleLimit ~= samples.count && share.isFinite && leastShare.isFinite, .parameters)
        try ImageGPU.requireWork(samples.reduce(0) { reads, sample in reads + sample.reads }, into: target)
        try RenderingError.require(samples.allSatisfy { sample in 1...WarpParameters.mapLimit ~= sample.maps.count && (0..<4).allSatisfy { sample.gains[$0].isFinite } }, .parameters)
        let steady = try samples.map { sample throws(RenderingError) in try Self.steady(sample.maps, keeping: 0, frame: target) }
        let weight = samples.reduce(SIMD4<Float>.zero) { sum, sample in sum + sample.gains }
        let groups = Array(samples.indices).chunked { one, next in samples[one].isGrouped && samples[next].isGrouped }.flatMap { run in Array(run).chunks(ofCount: WarpParameters.groupSamples) }
        let sums = try groups.dropLast().map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let drawn = try groups.enumerated().map { index, group throws(RenderingError) in
            let encoded = group.map { ImageRecord(WarpSampleParameters(gains: samples[$0].gains), followedBy: steady[$0].records) }
            let parameters = WarpParameters(share: VaryingParameters(coverage: .init(), value: share, least: leastShare), weight: weight, samples: UInt32(group.count), reserved: 0)
            let record = ImageRecord(parameters, attaching: [(\.share.coverage, shareCoverage)], prefixed: false, followedBy: encoded)
            try ImageGPU.requireDisjoint([source] + record.reads, from: target)
            let buffer = try target.device.buffer(copying: record.bytes.span)
            return ImageGPU.kernel(
                group.count > 1 ? "warped_group" : "warped", into: index < sums.count ? sums[index] : target, reading: [source, index > 0 ? sums[index - 1] : nil], buffers: [.buffer(buffer)],
                indirectReads: record.reads)
        }
        return steady.flatMap(\.passes) + drawn
    }

    private static func steady(_ maps: [Map], keeping kept: Int, frame: any MTLTexture) throws(RenderingError) -> (records: [ImageRecord], passes: [Pass]) {
        let turbulent = maps.indices.filter { maps[$0].coordinates.isTurbulent }
        switch turbulent.dropLast(kept).last {
        case let last?:
            let places = try ImageGPU.surface(frame)
            let baked = try coordinates(Array(maps[...last]), record: STMapParameters(width: 0, height: 0, open: 1), into: places)
            var read = maps[last]
            read.coordinates = .image(places)
            let rest = try steady([read] + maps[(last + 1)...], keeping: kept, frame: frame)
            return (rest.records, baked + rest.passes)
        case nil:
            let posed = try maps.map { map throws(RenderingError) -> (record: ImageRecord, passes: [Pass]) in
                switch map.coordinates {
                case .shake(let time, let shake, _, _):
                    let pose = try ImageGPU.surface(frame, width: 1, height: 1)
                    return (try map.encode(pose: pose), [ImageGPU.kernel("shake_pose", into: pose, buffers: [.value(ShakePose(shake: shake, time: time))])])
                default: return (try map.encode(), [])
                }
            }
            return (posed.map(\.record), posed.flatMap(\.passes))
        }
    }

    private static func coordinates(_ maps: [Map], record: STMapParameters, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let (encoded, passes) = try steady(maps, keeping: 1, frame: target)
        let record = ImageRecord(record, prefixed: false, followedBy: [ImageRecord(followedBy: encoded)])
        try ImageGPU.requireDisjoint(record.reads, from: target)
        let buffer = try target.device.buffer(copying: record.bytes.span)
        return passes + [ImageGPU.kernel("st_map", into: target, buffers: [.buffer(buffer)], indirectReads: record.reads)]
    }

    package static func chain(_ maps: [Map]) throws(RenderingError) -> [UInt8] {
        try RenderingError.require(1...WarpParameters.mapLimit ~= maps.count, .parameters)
        let record = ImageRecord(followedBy: try maps.map { map throws(RenderingError) in try map.encode() })
        try RenderingError.require(maps.count { $0.coordinates.isTurbulent } <= 1 && record.reads.isEmpty && maps.allSatisfy { !$0.coordinates.needsWindow }, .parameters)
        return record.bytes
    }

    public static func slopes(of height: any MTLTexture, reach: Float = 1) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        try RenderingError.require(reach.isFinite && reach > 0, .parameters)
        let slopes = try ImageGPU.surface(height, format: .rg16Float)
        return (slopes, [ImageGPU.kernel("relief_slopes", into: slopes, reading: [height], buffers: [.value(ReliefSlopes(reach: reach))])])
    }

    public static func coordinateMap(_ maps: [Map], source: SIMD2<UInt32>, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(1...WarpParameters.mapLimit ~= maps.count && source.x > 0 && source.y > 0 && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), .parameters)
        return try coordinates(maps, record: STMapParameters(width: source.x, height: source.y, open: 0), into: target)
    }

    public static func fittedEdges(of lens: ProjectionParameters, on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let edges = try ImageGPU.texture(on: device, width: Int(max(lens.width, lens.height)) + 1, height: 4, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        return (edges, [ImageGPU.kernel("fitted_edges", into: edges, buffers: [.value(FittedProjectionEdges(lens: lens))])])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LensDistortionParameters {
    public init(k1: Float, k2: Float, p1: Float, p2: Float, k3: Float) {
        let a = 7 * Double(k3)
        let b = 5 * Double(k2)
        let c = 3 * Double(k1)
        func roots() -> [Double] {
            switch (a, b) {
            case (0, 0): return c < 0 ? [-1 / c] : []
            case (0, _):
                let discriminant = (-4 * b).addingProduct(c, c)
                let q = -0.5 * (c + copysign(discriminant.squareRoot(), c))
                return discriminant >= 0 ? [q / b, 1 / q] : []
            default:
                let shift = b / (3 * a)
                let p = (c / (3 * a)).addingProduct(-shift, shift)
                let q = (0.5 / a).addingProduct(shift, shift * shift - 0.5 * c / a)
                let cube = p * p * p
                let discriminant = cube.addingProduct(q, q)
                let tolerance = cube.ulp + (q * q).ulp
                switch discriminant {
                case let value where value > tolerance:
                    let u = cbrt(-q - copysign(value.squareRoot(), q))
                    return [u - p / u - shift]
                case let value where value < -tolerance:
                    let radius = (-p).squareRoot()
                    let angle = acos(min(max(-q / (-cube).squareRoot(), -1), 1)) / 3
                    return (0..<3).map { 2 * radius * cos(angle - 2 * .pi * Double($0) / 3) - shift }
                default:
                    let u = cbrt(-q)
                    return [2 * u - shift, -u - shift]
                }
            }
        }
        func positive(_ x: Double) -> Bool { x.isFinite && x > 0 }
        func refined(_ x: Double) -> Double {
            let value = 1.0.addingProduct(x, c.addingProduct(x, b.addingProduct(a, x)))
            let derivative = c.addingProduct(x, (2 * b).addingProduct(3 * a, x))
            let next = x - value / derivative
            return positive(next) && abs(value) > Double.ulpOfOne ? next : x
        }
        let first = roots().lazy.filter(positive).map { refined(refined($0)) }.min()
        let fold = first.map { Float($0) } ?? .infinity
        self.init(k1: k1, k2: k2, p1: p1, p2: p2, k3: k3, fold: fold)
    }

    public func distorted(_ point: SIMD2<Float>) -> SIMD2<Float>? {
        let squared = simd_length_squared(point)
        let mapped = mapping(point, squared: squared).point
        return squared <= fold && mapped.x.isFinite && mapped.y.isFinite ? mapped : nil
    }

    public func undistorted(_ point: SIMD2<Float>) -> SIMD2<Float>? {
        let reach = simd_length(point)
        let tolerance = 2 * Float.ulpOfOne * max(1, reach)
        switch (p1, p2, fold.isFinite) {
        case (0, 0, true) where reach > mapping(SIMD2(fold.squareRoot(), 0), squared: fold).point.x + tolerance: return nil
        default: break
        }

        func evaluate(_ guess: SIMD2<Float>) -> (point: SIMD2<Float>, step: SIMD2<Float>, error: Float)? {
            let squared = simd_length_squared(guess)
            let mapped = mapping(guess, squared: squared)
            let determinant = (-mapped.mixed * mapped.mixed).addingProduct(mapped.diagonal.x, mapped.diagonal.y)
            let residual = mapped.point - point
            let valid = squared <= fold && mapped.diagonal.x > 0 && determinant > 0
            let step = { (SIMD2(mapped.diagonal.y, mapped.diagonal.x) * residual - mapped.mixed * SIMD2(residual.y, residual.x)) / determinant }
            return valid ? (guess, step(), simd_length(residual)) : nil
        }

        let squared = simd_length_squared(point)
        let fraction: Float = squared > fold ? (fold / squared).squareRoot() * (1 - Float.ulpOfOne) : 1
        let start = evaluate(point * fraction).flatMap { $0.error < reach ? $0 : nil } ?? (.zero, -point, reach)
        let precision = Float.significandBitCount + 1
        let estimates = sequence(first: start) { held in
            switch held.error > tolerance && held.step != .zero && held.step.x.isFinite && held.step.y.isFinite {
            case true:
                (0..<precision).lazy.compactMap { index in
                    let fraction = Float(sign: .plus, exponent: -index, significand: 1)
                    return evaluate(held.point - held.step * fraction)
                }.first { $0.error < held.error }
            case false: nil
            }
        }
        return reach.isFinite ? estimates.prefix(2 * precision + 1).first { $0.error <= tolerance }?.point : nil
    }

    private func mapping(_ point: SIMD2<Float>, squared: Float) -> (point: SIMD2<Float>, diagonal: SIMD2<Float>, mixed: Float) {
        let tangential = SIMD2(p2, p1)
        let radial = k1.addingProduct(squared, k2.addingProduct(squared, k3))
        let slope = k1.addingProduct(squared, (2 * k2).addingProduct(squared, 3 * k3))
        let scale = (1 + 2 * simd_dot(point, tangential)).addingProduct(radial, squared)
        let diagonal = scale + point * (2 * slope * point + 4 * tangential)
        let mixed = 2 * (slope * point.x * point.y + simd_dot(point, SIMD2(p1, p2)))
        return (point * scale + squared * tangential, diagonal, mixed)
    }
}
