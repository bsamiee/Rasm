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

private struct TileCells {
    private struct Highlight {
        let roughness: material_property
        let moment: material_property
        let variance: material_property
        let covariance: material_property
    }

    private static let highlights = [
        Highlight(roughness: .specular_roughness, moment: .anisotropy, variance: .slope_variance, covariance: .slope_covariance),
        Highlight(roughness: .haze_roughness, moment: .haze_anisotropy, variance: .slope_variance, covariance: .slope_covariance),
        Highlight(roughness: .coat_roughness, moment: .coat_anisotropy, variance: .coat_slope_variance, covariance: .coat_slope_covariance)
    ]

    private let uniform: material_texel
    private let rows: [Int: [SIMD4<Float>]]

    static var rowMask: UInt64 {
        let hidden: [material_property] = highlights.flatMap { held in [held.variance, held.covariance] } + [.slope]
        let rows: [Int] = Array(0..<(shading_surface_tile_slope / 4)) + hidden.map { property in Int(property.rawValue) / 4 }
        return rows.reduce(into: UInt64(0)) { mask, row in mask |= UInt64(1) << UInt64(row) }
    }

    init(_ maps: MaterialMaps) {
        let held = (0..<UInt64.bitWidth).filter { row in maps.rowMask >> UInt64(row) & 1 == 1 }
        uniform = maps.uniform
        rows = Dictionary(uniqueKeysWithValues: held.enumerated().map { slice, row in (row, maps.rows?.texels(slice: slice) ?? []) })
    }

    func lanes(scaling lengths: Set<Int>, by scale: Float) -> [[Float]] {
        let resolved = Dictionary(uniqueKeysWithValues: Self.highlights.flatMap(resolved))
        let own = (0..<shading_surface_tile_slope).map { lane in (resolved[lane] ?? values(lane)).map { value in lengths.contains(lane) ? value * scale : value } }
        return own + [values(place(.slope)), values(place(.slope) + 1)]
    }

    private func place(_ property: material_property) -> Int { Int(property.rawValue) }

    private func values(_ lane: Int) -> [Float] {
        let even = withUnsafeBytes(of: uniform) { bytes in unsafe bytes.loadUnaligned(fromByteOffset: lane * MemoryLayout<Float>.stride, as: Float.self) }
        return rows[lane / 4].map { texels in texels.map { texel in texel[lane % 4] } } ?? [even]
    }

    private func resolved(_ held: Highlight) -> [(Int, [Float])] {
        let (roughness, moment, variance, covariance) = (place(held.roughness), place(held.moment), place(held.variance), place(held.covariance))
        let read = [roughness, moment, moment + 1, variance, covariance, covariance + 1].map(values)
        let found = (0..<(read.map(\.count).max() ?? 1)).map { cell in
            let at = read.map { values in values[min(cell, values.count - 1)] }
            return material_highlight_resolved(material_highlight(roughness: at[0], moment: packed_float2(x: at[1], y: at[2])), at[3], packed_float2(x: at[4], y: at[5]))
        }
        return [(roughness, found.map(\.roughness)), (moment, found.map(\.moment.x)), (moment + 1, found.map(\.moment.y))]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialProgram {
    @concurrent public func tile(spanning width: Float = 0, pointsPerMeter points: Float, cellLength: Float = 1) async throws(RenderingError) -> MaterialTile {
        try RenderingError.require(points > 0 && cellLength > 0, .parameters)
        let meters = width > 0 ? width : self.width
        let (side, most) = (max(1, Int((meters * points / cellLength).rounded(.up))), library.device.maximumTexture2DExtent)
        try RenderingError.require(side <= most, .capacity(side, limit: most))
        let maps = try await MaterialBake(self, over: domain(spanning: meters, texels: SIMD2(repeating: side))).maps(of: TileCells.rowMask, storage: .shared)
        let measured = library.channels.values.filter { channel in channel.unit == parameter_unit_meter }
        let lengths = Set(measured.flatMap { channel -> [Int] in (0..<channel.lanes).map { lane in Int(channel.property.rawValue) + lane } })
        let lanes = TileCells(maps).lanes(scaling: lengths, by: points)
        let (own, across, down) = (lanes.prefix(shading_surface_tile_slope), lanes[shading_surface_tile_slope], lanes[shading_surface_tile_slope + 1])
        let varying = lanes.enumerated().filter { place, values -> Bool in
            let usual: Float = place < shading_surface_tile_slope ? values[0] : 0
            return values.contains { value in value != usual }
        }
        let farthest: [Float] = own.map { values in values.max { one, other in abs(one) < abs(other) } ?? 0 }
        let steepest = (0..<max(across.count, down.count)).reduce(Float(0)) { most, cell in
            let slope = SIMD2<Float>(across[min(cell, across.count - 1)], down[min(cell, down.count - 1)])
            return max(most, (slope * slope).sum())
        }
        let extent = maps.extent * points
        let tile = shading_surface_tile(
            origin: .init(), extent: packed_float2(x: extent.x, y: extent.y), columns: UInt32(side), rows: UInt32(side), lanes: UInt32(varying.count), steepest: steepest.squareRoot())
        return MaterialTile(
            surface: farthest.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shading_surface_properties.self) },
            bytes: varying.isEmpty ? Data() : Self.bytes(of: tile, holding: varying.map { place, values in (UInt32(place), values) }), extent: extent)
    }

    private static func bytes(of tile: shading_surface_tile, holding lanes: [(place: UInt32, values: [Float])]) -> Data {
        let (cells, count) = (Int(tile.columns * tile.rows), lanes.count)
        let held = unsafe [Float16](unsafeUninitializedCapacity: cells * count) { held, filled in
            lanes.enumerated().forEach { index, lane in (0..<cells).forEach { cell in unsafe held[cell * count + index] = Float16(lane.values[min(cell, lane.values.count - 1)]) } }
            filled = cells * count
        }
        let parts: [Data] = [
            withUnsafeBytes(of: tile) { bytes in unsafe Data(bytes) }, lanes.map(\.place).withUnsafeBytes { bytes in unsafe Data(bytes) }, held.withUnsafeBytes { bytes in unsafe Data(bytes) }
        ]
        return parts.reduce(Data()) { whole, part in whole + part }
    }
}
