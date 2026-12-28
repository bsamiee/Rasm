internal import AsyncAlgorithms
internal import Concurrency
internal import Foundation
internal import Imaging
internal import MaterialsLayout
internal import Meshes
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum MaterialShape: Sendable {
    case sheet(across: Int = 1, down: Int = 1)
    case mesh(MaterialScene.Mesh)
}

struct PictureFile: Sendable {
    let name: String
    let lanes: Int
    var isDeep = false
    var isColor = false
    var gain = SIMD4<Float>.one
    var offset = SIMD4<Float>.zero
    var text: OrderedDictionary<String, String> = [:]

    func opened(in folder: URL, over domain: MaterialProgram.Domain) throws(RenderingError) -> PNGWriter {
        let texel = domain.placement.texel
        let picture = PNG(
            width: domain.width, height: domain.height, channels: lanes, isDeep: isDeep, isColor: isColor, pixelsPerMeter: texel > 0 ? UInt32(clamping: Int((1 / texel).rounded())) : 0, text: text)
        return try PNGWriter(picture, to: folder.appending(component: name))
    }

    func samples(_ count: Int, _ value: (Int) -> SIMD4<Float>) -> [UInt16] {
        let full = Float(isDeep ? UInt16.max : UInt16(UInt8.max))
        let shares = (0..<count).map { texel in value(texel) * gain + offset }
        return (0..<count * lanes).map { place in
            let (texel, lane) = place.quotientAndRemainder(dividingBy: lanes)
            let share = min(1, max(0, shares[texel][lane]))
            let coded: Float = isColor && lane < 3 ? shading_srgb_encoded(share) : share
            return UInt16((coded * full).rounded())
        }
    }
}

struct ExchangePicture: Sendable {
    static func relief(_ name: String) -> Self { Self(suffix: name, isDeep: true, second: .span) { point in SIMD4(0, point.height, 0, 1) } }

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

        func range(_ lane: Int) -> ClosedRange<Float> { least[lane]...max(least[lane], most[lane]) }

        func joined(_ other: Self) -> Self {
            Self(least: pointwiseMin(least, other.least), most: pointwiseMax(most, other.most), sum: sum + other.sum, count: count + other.count, isPartClear: isPartClear || other.isPartClear)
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
        let whole = picture.colors == .peak && color.max() > 0 ? color.max() : 1
        let second: Float =
            switch picture.second {
            case .unit: whole
            case .peak: most.y > 0 ? most.y : 1
            case .span: varies(1) ? most.y - bounds.least.y : 1
            }
        return SIMD4(whole, second, whole, 1)
    }

    func varies(_ lane: Int) -> Bool { bounds.least[lane] != most[lane] }

    func factor(_ lane: Int) -> Float { varies(lane) ? scale[lane] : most[lane] }

    func file(of stem: String) -> PictureFile {
        let isHeld = SIMD4<Float>((0..<4).map { lane -> Float in (lane < 3 && picture.isColor ? isColorful : varies(lane)) ? 1 : 0 })
        let gain: SIMD4<Float> = picture.isWhole ? .one : isHeld / scale
        let start: SIMD4<Float> = 1 - isHeld - offset / scale * isHeld
        return PictureFile(name: "\(stem)_\(picture.suffix).png", lanes: varies(3) ? 4 : 3, isDeep: picture.isDeep, isColor: picture.isColor, gain: gain, offset: picture.isWhole ? .zero : start)
    }
}

// --- [GEOMETRY]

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

    var bounds: (least: SIMD3<Float>, most: SIMD3<Float>) { (positions.reduce(SIMD3<Float>(repeating: .infinity), simd_min), positions.reduce(SIMD3<Float>(repeating: -.infinity), simd_max)) }

    private init(_ corners: [Corner]) {
        let held = OrderedSet(corners)
        (positions, normals, coordinates) = (held.map(\.position), held.map(\.normal), held.map(\.coordinate))
        triangles = corners.map { corner in UInt32(held.firstIndex(of: corner) ?? 0) }
    }

    init(_ shape: MaterialShape, over domain: MaterialProgram.Domain) throws(RenderingError) {
        switch shape {
        case .sheet(let across, let down):
            try RenderingError.require(across > 0 && down > 0, .parameters)
            let repeats = SIMD2(Float(across), Float(down))
            let extent = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
            let size: SIMD2<Float> = domain.placement.texel > 0 ? extent * repeats : repeats
            let corners: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)]
            self.init(corners.map { at -> Corner in Corner(position: SIMD3((at - 0.5) * size, 0), normal: SIMD3(0, 0, 1), coordinate: at * repeats) })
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
        let origin: SIMD3<Float> = frame.map { frame in SIMD3(frame.origin) } ?? .zero
        let places = stated.map { place in axes * place + origin }
        let turn = axes.inverse.transpose
        self.init(
            stride(from: 0, to: triangles.count, by: 3).flatMap { first -> [Corner] in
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
            let (across, up): (SIMD3<Float>, SIMD3<Float>) = (near * other.y - far * one.y, far * one.x - near * other.x)
            corners.forEach { corner in
                sums[corner].across += turn * across
                sums[corner].up += turn * up
            }
        }
        return zip(sums, normals).map { sum, normal in
            let across: SIMD3<Float> = sum.across - normal * simd_dot(normal, sum.across)
            let beside: SIMD3<Float> = abs(normal.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            let tangent = simd_normalize(simd_length_squared(across) > 0 ? across : simd_cross(normal, beside))
            return SIMD4(tangent, simd_dot(simd_cross(normal, tangent), sum.up) < 0 ? -1 : 1)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    func daylight(_ surface: shading_surface_properties) -> packed_float3 {
        var body = surface
        return unsafe surface.fluorescence.w > 0 ? runtime.daylight_read(&body) : packed_float3()
    }

    func exchanged(_ texel: material_texel) -> material_exchange { material_exchanged(texel, daylight(texel.surface)) }
}

extension MaterialBake {
    static let read: UInt64 = {
        let surface = MemoryLayout<shading_surface_properties>.size / MemoryLayout<SIMD4<Float>>.size
        let beside: [material_property] = [.height, .coat_height, .visibility, .slope_covariance, .coverage]
        let rows = Array(0..<surface) + beside.map { property in Int(property.rawValue) / SIMD4<Float>.scalarCount }
        return rows.reduce(0) { held, row in held | UInt64(1) << UInt64(row) }
    }()

    func measured(_ pictures: [ExchangePicture], within measure: material_measure) async throws(RenderingError) -> [String: MeasuredPicture] {
        let bounds = try await bounds(of: pictures.map(\.pack), within: measure, library.exchanged)
        let found = Dictionary(uniqueKeysWithValues: zip(pictures, bounds).map { picture, bounds in (picture.suffix, MeasuredPicture(picture: picture, bounds: bounds)) })
        return found.filter { _, held in held.picture.weight.map { weight in (found[weight.suffix]?.most[weight.lane] ?? 0) > 0 } ?? true }
    }

    func bounds<Surface: Sendable>(
        of reads: [@Sendable (Surface) -> SIMD4<Float>], within measure: material_measure, _ lower: @escaping @Sendable (material_texel) -> Surface
    ) async throws(RenderingError) -> [MeasuredPicture.Bounds] {
        var bounds = reads.map { _ in MeasuredPicture.Bounds() }
        try await texels(within: measure) { texels in
            texels.reduce(into: reads.map { _ in MeasuredPicture.Bounds() }) { held, texel in
                let surface = lower(texel.texel)
                (texel.isCovered ? reads.indices : 0..<0).forEach { index in held[index].take(reads[index](surface)) }
            }
        } take: { parts in
            bounds = parts.reduce(bounds) { held, part in zip(held, part).map { one, other in one.joined(other) } }
        }
        return bounds
    }

    func write<Surface: Sendable>(
        _ files: [(file: PictureFile, read: @Sendable (Surface) -> SIMD4<Float>)], to folder: URL, within measure: material_measure, of rows: UInt64 = MaterialBake.read,
        progress: (@Sendable (Double) async -> Void)?, _ lower: @escaping @Sendable (material_texel) -> Surface
    ) async throws(RenderingError) {
        let writers = try files.map { file, _ throws(RenderingError) in try file.opened(in: folder, over: domain) }
        try await texels(within: measure, of: rows, isWhole: !files.isEmpty, progress: progress) { texels in
            let surfaces = texels.map { texel in lower(texel.texel) }
            return files.map { file, read in file.samples(surfaces.count) { texel in read(surfaces[texel]) } }
        } take: { parts async throws(RenderingError) in
            _ = try await writers.indices.concurrentMap { index async throws(RenderingError) in try await writers[index].append(parts.flatMap { part in part[index] }) }
        }
    }

    func texels<Part: Sendable>(
        within measure: material_measure, of wanted: UInt64 = MaterialBake.read, isWhole: Bool = false, progress: (@Sendable (Double) async -> Void)? = nil,
        _ read: @escaping @Sendable ([(texel: material_texel, isCovered: Bool)]) -> Part, take: ([Part]) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let varying = measure.varying & wanted
        let (uniform, mask, isLaid) = (measure.least, isWhole ? max(varying, 1) : varying, domain.positions != nil)
        let rows = (0..<UInt64.bitWidth).filter { row in mask >> UInt64(row) & 1 == 1 }
        let (width, step) = (domain.width, max(1, (1 << 16) / domain.width))
        try await take(rows.isEmpty ? [read([(uniform, true)])] : [])
        try await bands(over: rows.isEmpty ? 0..<0 : 0..<domain.height, progress: progress) { lines async throws(RenderingError) in
            let texture = try texture(of: lines, rows: rows.count)
            try await write(Window(rows: texture, rowMask: mask, first: .init(x: 0, y: UInt32(lines.lowerBound))))
            let planes = rows.indices.map(texture.texels(slice:))
            let parts = await stride(from: 0, to: lines.count, by: step).map { first in first * width..<min(lines.count, first + step) * width }.concurrentMap { texels in
                read(
                    texels.map { texel in
                        var held = uniform
                        withUnsafeMutableBytes(of: &held) { bytes in
                            rows.indices.forEach { place in unsafe bytes.storeBytes(of: planes[place][texel], toByteOffset: rows[place] * MemoryLayout<SIMD4<Float>>.size, as: SIMD4<Float>.self) }
                        }
                        return (held, !isLaid || held.coverage > 0)
                    })
            }
            try await take(parts)
        }
    }
}

extension SIMD3<Float> { init(_ packed: packed_float3) { self.init(packed.x, packed.y, packed.z) } }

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
            placement: laid.placement, width: texels.x, height: texels.y, positions: texture(laid.positions), charts: texture(laid.charts),
            continuations: Array(UnsafeBufferPointer(start: laid.continuations, count: laid.continuation_count)), across: laid.across, down: laid.down, padding: Int(laid.padding))
    }
}
