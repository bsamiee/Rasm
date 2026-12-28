internal import AsyncAlgorithms
internal import Concurrency
internal import Foundation
internal import Imaging
public import MaterialsLayout
internal import Meshes
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialShape: Sendable {
    case none
    case sheet(across: Int = 1, down: Int = 1)
    case mesh(MaterialScene.Mesh)
}

struct ExchangePicture: Sendable {
    enum Fit: Sendable {
        case unit
        case peak
        case span
    }

    let suffix: String
    var isColor = false
    var isWhole = false
    var isDeep = false
    var isWritten = true
    var colors = Fit.unit
    var second = Fit.unit
    var weight: (suffix: String, lane: Int)? = nil
    let pack: @Sendable (material_exchange) -> SIMD4<Float>

    static func facing(_ slope: packed_float2) -> SIMD4<Float> {
        let normal = SIMD3(material_slope_normal(slope))
        return SIMD4(normal * 0.5 + 0.5, 1)
    }
}

struct MeasuredPicture: Sendable {
    struct Bounds: Sendable {
        var least = SIMD4<Float>(repeating: .infinity)
        var most = SIMD4<Float>(repeating: -.infinity)
        var sum = SIMD4<Double>.zero
        var count = 0.0
        var isPartClear = false

        mutating func take(_ value: SIMD4<Float>) {
            (least, most) = (pointwiseMin(least, value), pointwiseMax(most, value))
            (sum, count) = (sum + SIMD4<Double>(value), count + 1)
            isPartClear = isPartClear || value.w > 0 && value.w < 1
        }

        func joined(_ other: Self) -> Self {
            Self(
                least: pointwiseMin(least, other.least), most: pointwiseMax(most, other.most), sum: sum + other.sum, count: count + other.count, isPartClear: isPartClear || other.isPartClear)
        }
    }

    let picture: ExchangePicture
    let bounds: Bounds

    var most: SIMD4<Float> { bounds.most }
    var color: SIMD3<Float> { SIMD3(most.x, most.y, most.z) }
    var mean: SIMD4<Float> { SIMD4<Float>(bounds.sum / max(bounds.count, 1)) }
    var isMap: Bool { picture.isWritten && bounds.least != bounds.most }
    var isColorful: Bool { (0..<3).contains(where: varies) }
    var offset: SIMD4<Float> { SIMD4(0, picture.second == .span ? bounds.least.y : 0, 0, 0) }
    var scale: SIMD4<Float> {
        let whole = picture.colors == .peak && color.max() > 0 ? SIMD4(SIMD3(repeating: color.max()), 1) : SIMD4<Float>(repeating: 1)
        let second: Float =
            switch picture.second {
            case .unit: whole.y
            case .peak: most.y > 0 ? most.y : 1
            case .span: varies(1) ? most.y - bounds.least.y : 1
            }
        return SIMD4(whole.x, second, whole.z, whole.w)
    }

    func varies(_ lane: Int) -> Bool { bounds.least[lane] != most[lane] }

    func factor(_ lane: Int) -> Float { varies(lane) ? scale[lane] : most[lane] }

    func stored(_ value: SIMD4<Float>) -> SIMD4<Float> {
        let fitted = (value - offset) / scale
        let isHeld = SIMD4<Float>((0..<4).map { lane in lane < 3 && picture.isColor ? isColorful : varies(lane) }.map { isHeld in isHeld ? 1 : 0 })
        let shown = picture.isWhole ? value : fitted * isHeld + (1 - isHeld)
        return shown.clamped(lowerBound: .zero, upperBound: .one)
    }
}

// --- [READING] -------------------------------------------------------------------------

extension MaterialBake {
    private static let read: UInt64 = [material_property.height, .coat_height, .visibility, .slope_covariance, .coverage].reduce(
        (1 << UInt64(MemoryLayout<metal_surface_properties>.size / MemoryLayout<SIMD4<Float>>.size)) - 1
    ) { held, property in held | 1 << UInt64(Int(property.rawValue) / SIMD4<Float>.scalarCount) }

    func measured(_ pictures: [ExchangePicture]) async throws(RenderingError) -> [String: MeasuredPicture] {
        let parts = try await exchanged { texels, point in
            texels.reduce(into: pictures.map { _ in MeasuredPicture.Bounds() }) { held, texel in
                let (surface, isCovered) = point(texel)
                (isCovered ? pictures.indices : 0..<0).forEach { index in held[index].take(pictures[index].pack(surface)) }
            }
        }
        let bounds = parts.reduce(pictures.map { _ in MeasuredPicture.Bounds() }) { held, part in zip(held, part).map { one, other in one.joined(other) } }
        let found = Dictionary(uniqueKeysWithValues: zip(pictures, bounds).map { picture, bounds in (picture.suffix, MeasuredPicture(picture: picture, bounds: bounds)) })
        return found.filter { _, held in held.picture.weight.map { weight in (found[weight.suffix]?.most[weight.lane] ?? 0) > 0 } ?? true }
    }

    func encoded(_ pictures: some Collection<MeasuredPicture>, progress: (@Sendable (Double) async -> Void)?) async throws(RenderingError) -> [String: Data] {
        let maps = pictures.filter(\.isMap)
        let parts = try await exchanged(progress: progress) { texels, point in
            maps.map { map in
                let lanes = map.varies(3) ? 4 : 3
                let samples = texels.flatMap { texel -> [UInt16] in
                    let value = map.stored(map.picture.pack(point(texel).surface))
                    return (0..<lanes).map { lane in
                        let shown = map.picture.isColor && lane < 3 ? value[lane].encodedSRGB : value[lane]
                        return UInt16((shown * Float(map.picture.isDeep ? UInt16.max : UInt16(UInt8.max))).rounded())
                    }
                }
                return map.picture.isDeep ? samples.withUnsafeBytes { bytes in unsafe Data(bytes) } : Data(samples.map(UInt8.init(truncatingIfNeeded:)))
            }
        }
        let files = try maps.enumerated().map { index, map throws(RenderingError) in
            let pixels = parts.reduce(into: Data()) { held, part in held.append(part[index]) }
            let raster = PackedRaster(
                pixels: pixels, width: domain.width, height: domain.height, channels: map.varies(3) ? 4 : 3, bits: map.picture.isDeep ? 16 : 8, isColor: map.picture.isColor)
            return (map.picture.suffix, try raster.png(stating: [], texel: domain.placement.texel))
        }
        return Dictionary(uniqueKeysWithValues: files)
    }

    private func exchanged<Part: Sendable>(
        progress: (@Sendable (Double) async -> Void)? = nil,
        _ read: @escaping @Sendable (Range<Int>, (Int) -> (surface: material_exchange, isCovered: Bool)) -> Part
    ) async throws(RenderingError) -> [Part] {
        let measure = try await measure()
        let (uniform, mask, isLaid) = (measure.least, measure.varying & Self.read, domain.positions != nil)
        let rows = (0..<UInt64.bitWidth).filter { row in mask >> UInt64(row) & 1 == 1 }
        let (width, step) = (domain.width, max(1, (1 << 20) / domain.width / 16) * 16)
        var parts = rows.isEmpty ? [read(0..<1) { _ in (material_exchanged(uniform), true) }] : []
        try await stride(from: 0, to: rows.isEmpty ? 0 : domain.height, by: step).async.forEach { start async throws(RenderingError) in
            let lines = start..<min(domain.height, start + step)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: lines.count, mipmapped: false)
            (descriptor.textureType, descriptor.arrayLength, descriptor.usage, descriptor.storageMode) = (.type2DArray, rows.count, [.shaderRead, .shaderWrite], .shared)
            let texture = try library.device.texture(descriptor)
            try await write(Window(rows: texture, rowMask: mask, first: .init(x: 0, y: UInt32(start))))
            let planes = rows.indices.map(texture.texels(slice:))
            parts += try await stride(from: 0, to: lines.count, by: 16).map { first in first * width..<min(lines.count, first + 16) * width }.concurrentMap { texels throws(RenderingError) in
                read(texels) { texel in
                    var held = uniform
                    withUnsafeMutableBytes(of: &held) { bytes in
                        rows.indices.forEach { place in unsafe bytes.storeBytes(of: planes[place][texel], toByteOffset: rows[place] * MemoryLayout<SIMD4<Float>>.size, as: SIMD4<Float>.self) }
                    }
                    return (material_exchanged(held), !isLaid || held.coverage > 0)
                }
            }
            await progress?(Double(lines.upperBound) / Double(domain.height))
        }
        return parts
    }
}

extension Float { var encodedSRGB: Float { self <= 0.003_130_8 ? 12.92 * self : 1.055 * powf(self, 1 / 2.4) - 0.055 } }

// --- [GEOMETRY] ------------------------------------------------------------------------

struct ShapeVertices: Sendable {
    private struct Corner: Hashable {
        let position: SIMD3<Float>
        let normal: SIMD3<Float>
        let coordinate: SIMD2<Float>
    }

    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let coordinates: [SIMD2<Float>]
    let triangles: [UInt32]

    private init(_ corners: [Corner]) {
        let held = OrderedSet(corners)
        (positions, normals, coordinates) = (held.map(\.position), held.map(\.normal), held.map(\.coordinate))
        triangles = corners.map { corner in UInt32(held.firstIndex(of: corner) ?? 0) }
    }

    init?(_ shape: MaterialShape, over domain: MaterialProgram.Domain) throws(RenderingError) {
        switch shape {
        case .none: return nil
        case .sheet(let across, let down):
            try RenderingError.require(across > 0 && down > 0, .parameters)
            let repeats = SIMD2(Float(across), Float(down))
            let side = domain.placement.texel > 0 ? SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel : .one
            self.init(
                [SIMD2<Float>(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)].map { at in
                    Corner(position: SIMD3((at - 0.5) * side * repeats, 0), normal: SIMD3(0, 0, 1), coordinate: at * repeats)
                })
        case .mesh(let mesh): try self.init(mesh)
        }
    }

    private init(_ mesh: MaterialScene.Mesh) throws(RenderingError) {
        let arena = RecordArena()
        defer { withExtendedLifetime((mesh, arena)) {} }
        let body = unsafe mesh.record(in: arena)
        let triangles = unsafe Array(UnsafeBufferPointer(start: body.triangles, count: 3 * body.triangle_count))
        let stated = unsafe UnsafeBufferPointer(start: body.positions, count: body.vertex_count).map { place in SIMD3(place) }
        let normals = unsafe body.normals.map { first in unsafe UnsafeBufferPointer(start: first, count: triangles.count).map { normal in SIMD3(normal) } }
        let coordinates = unsafe body.coordinates.map { first in unsafe Array(UnsafeBufferPointer(start: first, count: triangles.count)) } ?? []
        try RenderingError.require(!coordinates.isEmpty && triangles.allSatisfy { vertex in Int(vertex) < stated.count }, .requiredInput)
        let frame = unsafe body.frame.map { frame in unsafe frame.pointee }
        let axes = frame.map { frame in simd_float3x3(SIMD3(frame.x), SIMD3(frame.y), SIMD3(frame.z)) } ?? matrix_identity_float3x3
        let isMirrored = axes.determinant < 0
        let places = stated.map { place in axes * place + (frame.map { frame in SIMD3(frame.origin) } ?? .zero) }
        let turn = axes.inverse.transpose
        self.init(
            stride(from: 0, to: triangles.count, by: 3).flatMap { first in
                let corners = (isMirrored ? [0, 2, 1] : [0, 1, 2]).map { corner in first + corner }
                let held = corners.map { corner in places[Int(triangles[corner])] }
                let flat = simd_normalize(simd_cross(held[1] - held[0], held[2] - held[0]))
                return zip(corners, held).map { corner, position in
                    Corner(position: position, normal: normals.map { normals in simd_normalize(turn * normals[corner]) } ?? flat, coordinate: coordinates[corner])
                }
            })
    }

    var tangents: [SIMD4<Float>] {
        var sums = [(across: SIMD3<Float>, up: SIMD3<Float>)](repeating: (.zero, .zero), count: positions.count)
        stride(from: 0, to: triangles.count, by: 3).forEach { first in
            let corners = (0..<3).map { corner in Int(triangles[first + corner]) }
            let (near, far) = (positions[corners[1]] - positions[corners[0]], positions[corners[2]] - positions[corners[0]])
            let (one, other) = (coordinates[corners[1]] - coordinates[corners[0]], coordinates[corners[2]] - coordinates[corners[0]])
            let turn: Float = one.x * other.y - other.x * one.y < 0 ? -1 : 1
            corners.forEach { corner in
                sums[corner].across += turn * (near * other.y - far * one.y)
                sums[corner].up += turn * (far * one.x - near * other.x)
            }
        }
        return zip(sums, normals).map { sum, normal in
            let across = sum.across - normal * simd_dot(normal, sum.across)
            let tangent = simd_normalize(simd_length_squared(across) > 0 ? across : simd_cross(normal, abs(normal.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)))
            return SIMD4(tangent, simd_dot(simd_cross(normal, tangent), sum.up) < 0 ? -1 : 1)
        }
    }
}

extension SIMD3<Float> { init(_ packed: packed_float3) { self.init(packed.x, packed.y, packed.z) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func domain(
        over mesh: MaterialScene.Mesh, texels: SIMD2<Int>, padding: Int = 8, tile: SIMD2<Float> = .zero, slot: UInt32 = .max
    ) async throws(RenderingError) -> MaterialProgram.Domain {
        try RenderingError.checkCancellation()
        let arena = RecordArena()
        defer { withExtendedLifetime((self, mesh, arena)) {} }
        let body = unsafe mesh.record(in: arena)
        let raster = mesh_raster(slot: slot, corner: tile, width: UInt32(clamping: texels.x), height: UInt32(clamping: texels.y), reach: UInt32(clamping: padding))
        let atlas = try unsafe runtime.made { atlas, error in unsafe runtime.atlas_create(handle, arena.stored(body).unsafelyUnwrapped, arena.stored(raster).unsafelyUnwrapped, atlas, error) }
        defer { unsafe runtime.atlas_destroy(atlas) }
        let laid = unsafe runtime.atlas_domain_read(atlas)
        func texture(_ held: UnsafeMutableRawPointer?) -> (any MTLTexture)? { unsafe held.flatMap { held in unsafe Unmanaged<AnyObject>.fromOpaque(held).takeUnretainedValue() as? any MTLTexture } }
        return unsafe MaterialProgram.Domain(
            placement: laid.placement, width: texels.x, height: texels.y, positions: texture(laid.positions), charts: texture(laid.charts), across: laid.across, down: laid.down,
            padding: Int(laid.padding))
    }
}
