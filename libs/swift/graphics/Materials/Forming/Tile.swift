internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
public import Imaging
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialTile: Equatable, Sendable {
    public let surface: shading_surface_properties
    public let bytes: Data
    public let extent: SIMD2<Float>

    public static func == (one: Self, other: Self) -> Bool { identical(one.surface, other.surface) && one.bytes == other.bytes && one.extent == other.extent }
}

extension Array where Element == SIMD4<Float> { fileprivate subscript(lane index: Int) -> Float { self[index / Element.scalarCount][index % Element.scalarCount] } }

private struct Highlight: Sendable {
    let roughness: Int
    let moment: Int
    let variance: Int
    let covariance: Int

    init(_ roughness: material_property, _ moment: material_property, _ variance: material_property, _ covariance: material_property) {
        self.roughness = Int(roughness.rawValue)
        self.moment = Int(moment.rawValue)
        self.variance = Int(variance.rawValue)
        self.covariance = Int(covariance.rawValue)
    }

    var outputs: [Int] { [roughness, moment, moment + 1] }
    var inputs: [Int] { outputs + [variance, covariance, covariance + 1] }

    func resolve(_ values: [SIMD4<Float>], into surface: inout [Float]) {
        let own = material_exchange_stated(values[lane: roughness], SIMD2(values[lane: moment], values[lane: moment + 1]))
        let axis = packed_float2(x: values[lane: covariance], y: values[lane: covariance + 1])
        let resolved = material_highlight_resolved(own, values[lane: variance], axis)
        (surface[roughness], surface[moment], surface[moment + 1]) = (resolved.roughness, resolved.moment.x, resolved.moment.y)
    }
}

private struct TilePacking {
    private static let highlights = [
        Highlight(.specular_roughness, .anisotropy, .slope_variance, .slope_covariance), Highlight(.haze_roughness, .haze_anisotropy, .slope_variance, .slope_covariance),
        Highlight(.coat_roughness, .coat_anisotropy, .coat_slope_variance, .coat_slope_covariance)
    ]

    let side: Int
    let extent: SIMD2<Float>
    let rowMask: UInt64
    private let lanes: [(number: Int, source: Int, scale: Float, isResolved: Bool)]
    private let changing: [Highlight]
    private let uniform: [SIMD4<Float>]
    private var surface: [Float]
    private var varying: [Bool]
    private var steepest: Float = 0

    init(_ measure: material_measure, over bake: MaterialBake, pointsPerMeter points: Float) {
        let lengths = Set(bake.library.stored.lazy.filter { channel in channel.unit == .meter }.flatMap(\.components).filter { $0 < shading_surface_tile_slope })
        func varies(_ source: Int) -> Bool { measure.least[source] != measure.most[source] }
        let active = Self.highlights.filter { highlight in highlight.inputs.contains(where: varies) }
        let resolved = Set(active.flatMap(\.outputs))
        let slope = Int(material_property.slope.rawValue)
        let sources = chain(0..<shading_surface_tile_slope, slope..<(slope + Int(material_property.slope.lanes)))
        let selected = sources.enumerated().filter { number, source in varies(source) || resolved.contains(source) || number >= shading_surface_tile_slope && measure.least[source] != 0 }
        let needed = chain(selected.lazy.map(\.element), active.lazy.flatMap(\.inputs))
        let mask = needed.lazy.filter(varies).reduce(UInt64.zero) { mask, source in mask | (1 << (source / SIMD4<Float>.scalarCount)) }
        (side, extent, rowMask) = (mask == 0 ? 1 : bake.domain.width, bake.domain.extent * points, mask)
        changing = active
        uniform = unsafe RecordLayout.read(measure.least, count: Int(material_texel_rows), as: SIMD4<Float>.self)
        lanes = selected.map { number, source in (number, source, lengths.contains(source) ? points : 1, resolved.contains(source)) }
        varying = lanes.map { !$0.isResolved }
        surface = (0..<shading_surface_tile_slope).map { source in
            let (low, high) = (measure.least[source], measure.most[source])
            let value = abs(low) > abs(high) ? low : high
            return (lengths.contains(source) ? value * points : value).finiteValue
        }
        Self.highlights.forEach { highlight in highlight.resolve(uniform, into: &surface) }
    }

    var samples: Int { side * side * lanes.count }
    var byteCount: Int { lanes.isEmpty ? 0 : Self.start(lanes.count) + samples * MemoryLayout<Float16>.stride }

    private static func start(_ count: Int) -> Int { MemoryLayout<shading_surface_tile>.size + count * MemoryLayout<UInt32>.stride }

    mutating func write(_ planes: [(row: Int, samples: [SIMD4<Float>])], lines: Range<Int>, into bytes: consuming MutableRawSpan) throws(RenderingError) {
        let start = Self.start(lanes.count)
        let limit = Float(Float16.greatestFiniteMagnitude)
        var input = uniform
        var highlights = surface
        steepest = try lines.folded(from: steepest) { maximum, line throws(RenderingError) in
            try RenderingError.checkCancellation()
            return (line * side..<(line + 1) * side).reduce(maximum) { peak, cell in
                let local = cell - lines.lowerBound * side
                planes.forEach { row, samples in input[row] = samples[local] }
                changing.forEach { highlight in highlight.resolve(input, into: &highlights) }
                var slope = SIMD2<Float>.zero
                lanes.enumerated().forEach { index, lane in
                    let value = (lane.isResolved ? highlights[lane.source] : input[lane: lane.source] * lane.scale).finiteValue
                    let sample = Float16(max(-limit, min(limit, value)))
                    switch lane.number {
                    case shading_surface_tile_slope...: slope[lane.number - shading_surface_tile_slope] = Float(sample)
                    case let number where lane.isResolved:
                        let held = surface[number]
                        varying[index] = varying[index] || cell > 0 && value != held
                        surface[number] = cell == 0 || abs(value) > abs(held) ? value : held
                    default: break
                    }
                    bytes.storeBytes(of: sample, toByteOffset: start + (cell * lanes.count + index) * MemoryLayout<Float16>.stride, as: Float16.self)
                }
                return max(peak, (slope * slope).sum())
            }
        }
    }

    private var fallback: shading_surface_properties { unsafe surface.span.bytes.unsafeLoadUnaligned(as: shading_surface_properties.self) }
    var flat: MaterialTile { MaterialTile(surface: fallback, bytes: Data(), extent: extent) }

    private func compact(_ kept: [Int], into bytes: consuming MutableRawSpan) throws(RenderingError) {
        let stride = MemoryLayout<Float16>.stride
        let (start, target) = (Self.start(lanes.count), Self.start(kept.count))
        try (0..<(side * side)).chunks(ofCount: side).forEach { cells throws(RenderingError) in
            try RenderingError.checkCancellation()
            cells.forEach { cell in
                let input = start + cell * lanes.count * stride
                let output = target + cell * kept.count * stride
                kept.enumerated().forEach { index, source in
                    let sample = bytes.load(fromByteOffset: input + source * stride, as: Float16.self)
                    bytes.storeBytes(of: sample, toByteOffset: output + index * stride, as: Float16.self)
                }
            }
        }
    }

    func tile(in data: consuming Data) throws(RenderingError) -> MaterialTile {
        let kept = lanes.indices.filter { varying[$0] }
        let count = kept.count
        switch count {
        case 0: return flat
        case lanes.count: break
        default:
            try compact(kept, into: data.mutableBytes)
            data.count = Self.start(count) + side * side * count * MemoryLayout<Float16>.stride
        }
        let header = shading_surface_tile(
            origin: .init(), extent: packed_float2(x: extent.x, y: extent.y), columns: UInt32(side), rows: UInt32(side), lanes: UInt32(count), steepest: steepest.squareRoot())
        data.store(header, at: 0)
        kept.enumerated().forEach { index, source in data.store(UInt32(lanes[source].number), at: MemoryLayout<shading_surface_tile>.size + index * MemoryLayout<UInt32>.stride) }
        return MaterialTile(surface: fallback, bytes: data, extent: extent)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialProgram {
    @concurrent public func tile(spanning width: Float = 0, pointsPerMeter points: Float, cellLength: Float = 1, within memory: PixelBudget = .memory) async throws(RenderingError) -> MaterialTile {
        try RenderingError.checkCancellation()
        let meters = width == 0 ? self.width : width
        let length = meters * points
        try RenderingError.require(meters.isFinite && meters > 0 && length.isFinite && length > 0 && cellLength.isFinite && cellLength > 0, .parameters)
        let device = try library.requiredDevice
        let (cells, most) = (max(1, (length / cellLength).rounded(.up)), device.maximumTexture2DExtent)
        try RenderingError.require(cells <= Float(most), .outside(1...Double(most)), stating: "The tile takes \(cells) cells a side, and this GPU takes \(most)")
        let bake = try MaterialBake(self, over: domain(spanning: meters, texels: SIMD2(repeating: Int(cells))))
        let rows = MaterialMaps.surface | MaterialMaps.rowMask(for: [.slope, .direction, .haze_direction, .coat_direction])
        let measure = try await bake.measured(rows)
        try RenderingError.checkCancellation()
        return try await TilePacking(measure, over: bake, pointsPerMeter: points).tile(from: bake, on: device, within: memory)
    }
}

extension TilePacking {
    func tile(from bake: MaterialBake, on device: any MTLDevice, within memory: PixelBudget) async throws(RenderingError) -> MaterialTile {
        try RenderingError.require(samples <= Int(UInt32.max), .capacity(samples, limit: Int(UInt32.max)))
        let size = byteCount
        let rows = MaterialMaps.rows(in: rowMask)
        switch rows.first {
        case nil where lanes.isEmpty: return flat
        case nil:
            return try await memory.holding(size) { () async throws(RenderingError) in
                var data = Data(count: size)
                var packing = self
                try packing.write([], lines: 0..<side, into: data.mutableBytes)
                return try packing.tile(in: data)
            }
        case .some:
            func storage(_ height: Int) -> Int {
                let texture = device.heapTextureSizeAndAlign(descriptor: bake.descriptor(height: height, rows: rows.count, storage: .shared))
                return texture.size + side * height * rows.count * MemoryLayout<SIMD4<Float>>.stride
            }
            let least = storage(1)
            let share = min(Int(clamping: bake.cost.allowed), memory.bytes / ProcessInfo.processInfo.activeProcessorCount)
            let limit = min(memory.bytes - size, max(least, share))
            try RenderingError.require(least <= limit, .capacity(size + least, limit: memory.bytes))
            let height = (1..<(side + 1)).partitioningIndex { storage($0) > limit } - 1
            return try await memory.holding(size + storage(height)) { () async throws(RenderingError) in
                var data = Data(count: size)
                var packing = self
                let strips = (0..<side).chunks(ofCount: height).lazy.chunked(on: \.count)
                try await strips.async.forEach { height, group async throws(RenderingError) in
                    let texture = try bake.texture(of: 0..<height, rows: rows.count)
                    try await group.async.forEach { lines async throws(RenderingError) in
                        try await bake.written(.init(rows: texture, rowMask: rowMask, first: .init(x: 0, y: UInt32(lines.lowerBound))))
                        let planes = try rows.enumerated().map { slice, row throws(RenderingError) in (row, try texture.rgba32FloatTexels(slice: slice)) }
                        try packing.write(planes, lines: lines, into: data.mutableBytes)
                    }
                }
                try RenderingError.checkCancellation()
                return try packing.tile(in: data)
            }
        }
    }
}
