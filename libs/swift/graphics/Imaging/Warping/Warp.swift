internal import Algorithms
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageWarp: Sendable {
    public enum Displacement: Sendable {
        case twirl(Twirl_parameters)
        case bulge(Bulge_parameters)
        case wave(Wave_parameters)
        case turbulence(Turbulence_parameters)
        case kaleidoscope(Kaleidoscope_parameters)
        case poles(Poles)
        case brush(Brush_stroke)
        case edgeCurl(Edge_curl)

        fileprivate var payload: (Displacement_code, ImageRecord) {
            switch self {
            case .twirl(let record): (.displacement_code_twirl, ImageRecord(record))
            case .bulge(let record): (.displacement_code_bulge, ImageRecord(record))
            case .wave(let record): (.displacement_code_wave, ImageRecord(record))
            case .turbulence(let record): (.displacement_code_turbulence, ImageRecord(record))
            case .kaleidoscope(let record): (.displacement_code_kaleidoscope, ImageRecord(record))
            case .poles(let record): (.displacement_code_poles, ImageRecord(record))
            case .brush(let record): (.displacement_code_brush, ImageRecord(record))
            case .edgeCurl(let record): (.displacement_code_edge_curl, ImageRecord(record))
            }
        }
    }

    public enum Coordinates: Sendable {
        case identity
        case image(any MTLTexture)
        case offsets(any MTLTexture, gain: metal_packed_float4x4)
        case gradient(slopes: any MTLTexture, offsets: (any MTLTexture)? = nil, gain: metal_packed_float3x2, light: (any MTLTexture)? = nil, refraction: Float = 1, dispersion: Float = 0)
        case planar(metal_packed_float4x4)
        case reprojection(output: metal_projection_parameters, input: metal_projection_parameters, rotation: SIMD4<Float>, outputWindow: (any MTLTexture)? = nil, inputWindow: (any MTLTexture)? = nil)
        case displacement(center: SIMD2<Float>, Displacement)
        case polar(center: SIMD2<Float>, inverse: Bool, feather: Float = 0)
        case grid(points: any MTLTexture)
        case shake(time: Float, pose: Pose_shake_parameters, motion: metal_packed_float3x2, placement: metal_packed_float3x2)

        fileprivate var isTurbulent: Bool {
            switch self {
            case .displacement(_, .turbulence): true
            default: false
            }
        }

        fileprivate var evaluations: Double {
            switch self {
            case .displacement(_, .turbulence(let parameters)):
                let source = parameters.source
                let detail = Double(source.octaves.detail)
                let octaves = detail.isFinite ? 1 + max(0, detail).rounded(.up) : 1
                let bending = source.distortion == 0 ? 0 : Double(max(source.stages, 1))
                let channels = source.basis == .perlin && source.perlin.fractal == .fbm ? 2.0 : 4.0
                return channels * (octaves + bending)
            case .displacement(_, .wave(let wave)): return Double(max(1, wave.count))
            case .displacement(_, .poles(let field)): return Double(max(1, field.count))
            default: return 1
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
        public var sampling: metal_sampling_code
        public var across: metal_wrap_mode_code
        public var down: metal_wrap_mode_code
        public var reach: Int32

        public init(_ coordinates: Coordinates, sampling: metal_sampling_code = .linear, across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp, reach: Int32 = 3) {
            self.coordinates = coordinates
            self.sampling = sampling
            self.across = across
            self.down = down
            self.reach = reach
        }

        private var window: Int {
            switch sampling {
            case .nearest: return 1
            case .linear: return 4
            case .cubic: return 16
            case .lanczos:
                let side = 2 * min(Int(reach), Int(metal_sampling_limit.reach.rawValue))
                return side * side
            }
        }

        fileprivate var evaluations: Double {
            switch coordinates {
            case .image: across == .periodic || down == .periodic ? 5 : 4
            case .offsets: Double(window)
            case .gradient(_, let offsets, _, _, _, _): Double(window) * (offsets == nil ? 1 : 2)
            case .grid: 16
            default: coordinates.evaluations
            }
        }

        fileprivate var support: (images: Int, texels: Int) {
            let read = sampling == .linear && across == down && across != .transparentBlack ? 1 : window
            switch coordinates {
            case .gradient(_, _, _, let light, _, let dispersion):
                let wavelengths = dispersion == 0 ? 1 : Int(visible_light.count)
                return light == nil ? (wavelengths, wavelengths * read) : (2 * wavelengths + 1, wavelengths * (read + window) + read)
            case .polar(_, true, let feather) where feather > 0: return (2, 2 * read)
            default: return (1, read)
            }
        }

        fileprivate func encode(pose: (any MTLTexture)? = nil) throws(RenderingError) -> ImageRecord {
            try RenderingError.require(reach > 0, .parameters)
            let map = { (kind: Coordinate_map_code) in Map_parameters(kind: kind, sampling: sampling, across: across, down: down, reach: reach) }
            switch coordinates {
            case .identity: return ImageRecord(map(.coordinate_map_code_composed))
            case .image(let coordinates): return ImageRecord(St_map_map_parameters(map: map(.coordinate_map_code_st_map), coordinates: .init()), attaching: [(\.coordinates, coordinates)])
            case .offsets(let plane, let gain): return ImageRecord(Offsets_map_parameters(map: map(.coordinate_map_code_offsets), plane: .init(), gain: gain), attaching: [(\.plane, plane)])
            case .gradient(let slopes, let plane, let gain, let light, let refraction, let dispersion):
                try RenderingError.require(refraction.isFinite && dispersion.isFinite, .parameters)
                return ImageRecord(
                    Gradient_map_parameters(map: map(.coordinate_map_code_gradient), slopes: .init(), gain: gain, plane: .init(), light: .init(), refraction: refraction, dispersion: dispersion),
                    attaching: [(\.slopes, slopes), (\.plane, plane), (\.light, light)])
            case .planar(let homography): return ImageRecord(Planar_map_parameters(map: map(.coordinate_map_code_planar), homography: homography))
            case .reprojection(let output, let input, let rotation, let outputWindow, let inputWindow):
                try RenderingError.require((output.kind != .fitted || outputWindow != nil) && (input.kind != .fitted || inputWindow != nil), .parameters)
                return ImageRecord(
                    Reprojection_map_parameters(map: map(.coordinate_map_code_reprojection), output: output, input: input, turn: rotation, output_window: .init(), input_window: .init()),
                    attaching: [(\.output_window, outputWindow), (\.input_window, inputWindow)])
            case .displacement(_, .wave(let wave)) where Int(wave.count) > Int(wave_count_limit): throw .unmet(.capacity(Int(wave.count), limit: Int(wave_count_limit)))
            case .displacement(_, .poles(let field)) where Int(field.count) > Int(pole_count_limit): throw .unmet(.capacity(Int(field.count), limit: Int(pole_count_limit)))
            case .displacement(let center, let displacement):
                let (kind, payload) = displacement.payload
                return ImageRecord(Displacement_map_parameters(map: map(.coordinate_map_code_displacement), center: center, field: kind), followedBy: [payload])
            case .polar(let center, let inverse, let feather):
                return ImageRecord(Polar_map_parameters(map: map(.coordinate_map_code_polar), inverse: inverse ? 1 : 0, center: center, feather: feather))
            case .grid(let points): return ImageRecord(Grid_map_parameters(map: map(.coordinate_map_code_grid), points: .init()), attaching: [(\.points, points)])
            case .shake(let time, let shake, let motion, let placement):
                switch pose {
                case let texel?: return ImageRecord(Posed_map_parameters(map: map(.coordinate_map_code_posed), pose: .init(), motion: motion, placed: placement), attaching: [(\.pose, texel)])
                case nil: return ImageRecord(Shaken_map_parameters(map: map(.coordinate_map_code_shaken), shake: shake, time: time, motion: motion, placed: placement))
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

        private var axis: Int {
            switch maps.last {
            case let map? where map.sampling != .nearest:
                let taps = Warped_parameters.axisLimit * Warped_parameters.axisLimit / map.support.images
                return min(2 * Int(map.reach) + 1, Int(Double(taps).squareRoot()))
            default: return 1
            }
        }

        fileprivate func reads(resamplingCoverage: Bool) -> Double {
            let taps = axis * axis
            let traces = axis == 1 ? 1 : 5
            let coverage = resamplingCoverage ? 4 * (axis == 1 ? 1 : traces + taps) : 0
            let evaluations = maps.reduce(0.0) { cost, map in cost + map.evaluations }
            return Double(traces) * evaluations + Double(taps * (maps.last?.support.texels ?? 0) + coverage)
        }

        fileprivate var fields: [Int] { maps.indices.filter { maps[$0].coordinates.isTurbulent } }
        fileprivate var isGrouped: Bool {
            maps.count <= Warped_parameters.groupMaps && axis <= Warped_parameters.groupAxis && maps.last?.support.images == 1 && !maps.contains { $0.coordinates.isTurbulent }
        }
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
        try RenderingError.require(1...Warped_parameters.sampleLimit ~= samples.count && share.isFinite && leastShare.isFinite, .parameters)
        try RenderingError.require(samples.allSatisfy { sample in 1...Warped_parameters.mapLimit ~= sample.maps.count && (0..<4).allSatisfy { sample.gains[$0].isFinite } }, .parameters)
        let prepared = try samples.map { sample throws(RenderingError) in try Self.prepare(sample.maps, frame: target) }
        let weight = samples.reduce(SIMD4<Float>.zero) { sum, sample in sum + sample.gains }
        let groups = samples.indices.chunked { one, next in samples[one].isGrouped && samples[next].isGrouped }.flatMap { run in run.chunks(ofCount: Warped_parameters.groupSamples) }
        let sums = try groups.dropLast().prefix(2).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let probes: [(WritableKeyPath<Placed_map_parameters, metal_table_texture>, SIMD2<Float>)] = [
            (\.center, .zero), (\.left, SIMD2(-0.5, 0)), (\.right, SIMD2(0.5, 0)), (\.top, SIMD2(0, -0.5)), (\.bottom, SIMD2(0, 0.5))
        ]
        let depths = samples.map(\.fields)
        let turbulent = zip(samples, depths).lazy.filter { _, fields in !fields.isEmpty }
        let probeCounts = turbulent.map { sample, _ -> Int in sample.maps.last?.sampling == .nearest ? 1 : probes.count }
        let count = probeCounts.max() ?? 0
        let planes = try probes.prefix(count).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
        let scratch = try Self.surfaces(for: depths.lazy.map(\.count).max() ?? 0, on: target)
        let placed = try samples.indices.map { index throws(RenderingError) -> (records: [ImageRecord], passes: [Pass]) in
            let fields = depths[index]
            return try fields.last.map { last throws(RenderingError) in
                let sample = samples[index]
                let records = prepared[index].records
                let end = last + 1
                let final = end == sample.maps.count
                let map = sample.maps[last]
                let header = Map_parameters(kind: .coordinate_map_code_placed, sampling: map.sampling, across: map.across, down: map.down, reach: map.reach)
                let sites = zip(probes, planes).prefix(sample.maps.last?.sampling == .nearest ? 1 : probes.count)
                let stages = try sites.map { site, plane throws(RenderingError) in
                    let parameters = St_map_parameters(width: final ? UInt32(source.width) : 0, height: final ? UInt32(source.height) : 0, open: 1, raw: 1, offset: site.1, previous: .init())
                    return try Self.coordinates(records[..<end], fields: fields, record: parameters, into: plane, scratch: scratch)
                }
                var placement = Placed_map_parameters()
                placement.map = header
                let prefix = ImageRecord(placement, attaching: sites.map { ($0.0.0, $0.1) })
                return ([prefix] + records[end...], prepared[index].passes + stages.joined())
            } ?? prepared[index]
        }
        let drawn = try groups.enumerated().map { index, group throws(RenderingError) -> [Pass] in
            let encoded = group.map { ImageRecord(Warp_sample_parameters(gains: samples[$0].gains), followedBy: placed[$0].records) }
            let parameters = Warped_parameters(share: metal_varying_parameters(coverage: .init(), value: share, least: leastShare), weight: weight, samples: UInt32(group.count), reserved: 0)
            let record = ImageRecord(parameters, attaching: [(\.share.coverage, shareCoverage)], prefixed: false, followedBy: encoded)
            try ImageGPU.requireDisjoint([source] + record.reads, from: target)
            let buffer = try target.device.buffer(copying: record.bytes.span)
            let name = group.count > 1 ? "warped_group" : "warped"
            let output = index + 1 == groups.count ? target : sums[index % sums.count]
            let previous = index > 0 ? sums[(index - 1) % sums.count] : nil
            let coverage = share != 0 && leastShare != 1 ? shareCoverage : nil
            let local = coverage.map { $0.width <= target.width && $0.height <= target.height } ?? false
            let reads = group.reduce(local ? 9.0 : 0.0) { reads, index in reads + samples[index].reads(resamplingCoverage: coverage != nil && !local) }
            let planned = Double(ImageGPU.dispatchWorkLimit) / (Double(target.width) * reads)
            let rows = Int(min(Double(target.height), max(1, planned)))
            let uses = record.reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
            let bindings = Pass.bindings([output, source, previous], buffers: [.buffer(buffer, accesses: uses)])
            return group.flatMap { placed[$0].passes }
                + stride(from: 0, to: target.height, by: rows).map { top in
                    let extent = MTLSize(width: target.width, height: min(rows, target.height - top), depth: 1)
                    let origin = Pass.Argument.value(SIMD3<UInt32>(0, UInt32(top), 0))
                    return Pass(name, bindings: bindings.merging([.buffer(Int(grid_origin_slot)): origin]) { bound, _ in bound }, library: .rendering, grid: .threads(extent))
                }
        }
        return Array(drawn.joined())
    }

    private static func prepare(_ maps: [Map], frame: any MTLTexture) throws(RenderingError) -> (records: [ImageRecord], passes: [Pass]) {
        let posed = try maps.map { map throws(RenderingError) -> (record: ImageRecord, passes: [Pass]) in
            switch map.coordinates {
            case .shake(let time, let shake, _, _):
                let pose = try ImageGPU.surface(frame, width: 1, height: 1)
                return (try map.encode(pose: pose), [ImageGPU.kernel("shake_pose", into: pose, buffers: [.value(Shake_pose(shake: shake, time: time))])])
            default: return (try map.encode(), [])
            }
        }
        return (posed.map(\.record), posed.flatMap(\.passes))
    }

    private static func surfaces(for fields: Int, on target: any MTLTexture) throws(RenderingError) -> [any MTLTexture] {
        try (0..<min(2, max(fields - 1, 0))).map { _ throws(RenderingError) in try ImageGPU.surface(target) }
    }

    private static func coordinates(
        _ records: ArraySlice<ImageRecord>, fields: [Int], record: St_map_parameters, into target: any MTLTexture, scratch: [any MTLTexture]
    ) throws(RenderingError) -> [Pass] {
        let boundaries = [records.startIndex] + fields.dropLast().map { $0 + 1 } + [records.endIndex]
        return try boundaries.adjacentPairs().enumerated().map { index, bounds throws(RenderingError) in
            let previous = index == 0 ? nil : scratch[(index - 1) % scratch.count]
            let final = bounds.1 == records.endIndex
            let output = final ? target : scratch[index % scratch.count]
            let stage = final ? record : St_map_parameters(width: 0, height: 0, open: 0, raw: 1, offset: record.offset, previous: .init())
            let maps = ImageRecord(followedBy: Array(records[bounds.0..<bounds.1]))
            let encoded = ImageRecord(stage, attaching: [(\.previous, previous)], prefixed: false, followedBy: [maps])
            try ImageGPU.requireDisjoint(encoded.reads, from: output)
            let buffer = try target.device.buffer(copying: encoded.bytes.span)
            return ImageGPU.kernel("st_map", into: output, buffers: [.buffer(buffer)], indirectReads: encoded.reads)
        }
    }

    package static func chain(_ maps: [Map]) throws(RenderingError) -> [UInt8] {
        try RenderingError.require(1...Warped_parameters.mapLimit ~= maps.count, .parameters)
        let record = ImageRecord(followedBy: try maps.map { map throws(RenderingError) in try map.encode() })
        try RenderingError.require(maps.count { $0.coordinates.isTurbulent } <= 1 && record.reads.isEmpty && maps.allSatisfy { !$0.coordinates.needsWindow }, .parameters)
        return record.bytes
    }

    public static func slopes(of height: any MTLTexture, reach: Float = 1) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        try RenderingError.require(reach.isFinite && reach > 0, .parameters)
        let slopes = try ImageGPU.surface(height, format: .rg16Float)
        return (slopes, [ImageGPU.kernel("relief_slopes", into: slopes, reading: [height], buffers: [.value(Relief_slopes(reach: reach))])])
    }

    public static func coordinateMap(_ maps: [Map], source: SIMD2<UInt32>, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(
            1...Warped_parameters.mapLimit ~= maps.count && source.x > 0 && source.y > 0 && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), .parameters)
        let (records, passes) = try prepare(maps, frame: target)
        let fields = Sample(maps).fields
        let record = St_map_parameters(width: source.x, height: source.y, open: 0, raw: 0, offset: .zero, previous: .init())
        return try passes + coordinates(records[...], fields: fields, record: record, into: target, scratch: surfaces(for: fields.count, on: target))
    }

    public static func fittedEdges(of lens: metal_projection_parameters, on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let edges = try ImageGPU.texture(on: device, width: Int(max(lens.width, lens.height)) + 1, height: 4, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        return (edges, [ImageGPU.kernel("fitted_edges", into: edges, buffers: [.value(Fitted_edges(lens: lens))])])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_lens_distortion_parameters {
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
