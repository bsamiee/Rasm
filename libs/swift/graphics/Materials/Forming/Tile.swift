public import Foundation
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialMaps {
    fileprivate static let highlights: [(roughness: material_property, moment: material_property, variance: material_property, covariance: material_property)] = [
        (.specular_roughness, .anisotropy, .slope_variance, .slope_covariance), (.haze_roughness, .haze_anisotropy, .slope_variance, .slope_covariance),
        (.coat_roughness, .coat_anisotropy, .coat_slope_variance, .coat_slope_covariance)
    ]

    fileprivate func tileLanes(scaling lengths: Set<Int>, by scale: Float) throws(RenderingError) -> [[Float]] {
        let planes = Dictionary(uniqueKeysWithValues: try Self.rows(in: rowMask).enumerated().map { slice, row throws(RenderingError) in (row, try rows?.rgba32FloatTexels(slice: slice) ?? []) })
        func input(_ lane: Int) -> (samples: [SIMD4<Float>]?, component: Int, uniform: Float) {
            let (row, component) = lane.quotientAndRemainder(dividingBy: SIMD4<Float>.scalarCount)
            return (planes[row], component, uniform[lane])
        }
        func values(_ lane: Int) -> [Float] {
            let held = input(lane)
            return held.samples?.map { sample in sample[held.component] } ?? [held.uniform]
        }
        let resolved = Dictionary(
            uniqueKeysWithValues: Self.highlights.flatMap { highlight -> [(Int, [Float])] in
                let (roughness, moment) = (Int(highlight.roughness.rawValue), Int(highlight.moment.rawValue))
                let (variance, covariance) = (Int(highlight.variance.rawValue), Int(highlight.covariance.rawValue))
                let read = [roughness, moment, moment + 1, variance, covariance, covariance + 1].map(input)
                let count = read.lazy.compactMap { held in held.samples?.count }.first ?? 1
                let found = (0..<count).map { cell in
                    func at(_ index: Int) -> Float { read[index].samples?[cell][read[index].component] ?? read[index].uniform }
                    return material_highlight_resolved(material_highlight(roughness: at(0), moment: packed_float2(x: at(1), y: at(2))), at(3), packed_float2(x: at(4), y: at(5)))
                }
                return [(roughness, found.map(\.roughness)), (moment, found.map(\.moment.x)), (moment + 1, found.map(\.moment.y))]
            })
        let own = (0..<shading_surface_tile_slope).map { lane in
            let held = resolved[lane] ?? values(lane)
            return lengths.contains(lane) ? held.map { value in value * scale } : held
        }
        let slope = Int(material_property.slope.rawValue)
        return own + [values(slope), values(slope + 1)]
    }
}

extension MaterialProgram {
    @concurrent public func tile(spanning width: Float = 0, pointsPerMeter points: Float, cellLength: Float = 1) async throws(RenderingError) -> MaterialTile {
        try RenderingError.require(width.isFinite && width >= 0 && points.isFinite && points > 0 && cellLength.isFinite && cellLength > 0, .parameters)
        let meters = width > 0 ? width : self.width
        let (cells, most) = (max(1, (meters * points / cellLength).rounded(.up)), try library.requiredDevice.maximumTexture2DExtent)
        try RenderingError.require(cells <= Float(most), .outside(1...Double(most)), stating: "The tile takes \(cells) cells a side, and this GPU takes \(most)")
        let side = Int(cells)
        let rows = MaterialMaps.highlights.reduce(MaterialMaps.surface | material_property.slope.rows) { mask, pair in mask | pair.variance.rows | pair.covariance.rows }
        let maps = try await MaterialBake(self, over: domain(spanning: meters, texels: SIMD2(repeating: side))).maps(of: rows, storage: .shared)
        let measured = library.channels.values.filter { channel in channel.unit == .meter }
        let lengths = Set(measured.flatMap(\.components))
        let lanes = try maps.tileLanes(scaling: lengths, by: points)
        let (own, across, down) = (lanes.prefix(shading_surface_tile_slope), lanes[shading_surface_tile_slope], lanes[shading_surface_tile_slope + 1])
        let varying = lanes.enumerated().filter { place, values -> Bool in
            let usual: Float = place < shading_surface_tile_slope ? values[0] : 0
            return values.contains { value in value != usual }
        }
        let samples = side * side * varying.count
        try RenderingError.require(samples <= Int(UInt32.max) + 1, .capacity(samples, limit: Int(UInt32.max) + 1))
        let farthest: [Float] = own.map { values in values.max { one, other in abs(one) < abs(other) } ?? 0 }
        let steepest = zip(across, down).reduce(Float(0)) { most, slope in max(most, slope.0 * slope.0 + slope.1 * slope.1) }
        let extent = maps.extent * points
        let tile = shading_surface_tile(
            origin: .init(), extent: packed_float2(x: extent.x, y: extent.y), columns: UInt32(side), rows: UInt32(side), lanes: UInt32(varying.count), steepest: steepest.squareRoot())
        return MaterialTile(
            surface: farthest.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shading_surface_properties.self) },
            bytes: varying.isEmpty ? Data() : Self.bytes(of: tile, holding: varying.map { place, values in (UInt32(place), values) }), extent: extent)
    }

    private static func bytes(of tile: shading_surface_tile, holding lanes: [(place: UInt32, values: [Float])]) -> Data {
        let (cells, count) = (Int(tile.columns) * Int(tile.rows), lanes.count)
        let places = MemoryLayout<shading_surface_tile>.size
        let samples = places + count * MemoryLayout<UInt32>.size
        var bytes = Data(count: samples + cells * count * MemoryLayout<Float16>.size)
        bytes.store(tile, at: 0)
        unsafe bytes.withUnsafeMutableBytes { bytes in
            lanes.enumerated().forEach { index, lane in
                unsafe bytes.storeBytes(of: lane.place, toByteOffset: places + index * MemoryLayout<UInt32>.size, as: UInt32.self)
                (0..<cells).forEach { cell in
                    let value = Float16(lane.values[min(cell, lane.values.count - 1)])
                    unsafe bytes.storeBytes(of: value, toByteOffset: samples + (cell * count + index) * MemoryLayout<Float16>.size, as: Float16.self)
                }
            }
        }
        return bytes
    }
}
