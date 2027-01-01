internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import Foundation
internal import Imaging
internal import MaterialsLayout
internal import Meshes
internal import OrderedCollections
internal import ParametersLayout
public import Rendering
public import ShadingLayout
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
    var texel: SIMD4<Float>? = nil
    var text: OrderedDictionary<String, String> = [:]

    func opened(in folder: URL, over domain: MaterialProgram.Domain) throws(RenderingError) -> PNGWriter {
        let density = texel == nil && domain.placement.texel > 0 ? UInt32(exactly: (1 / domain.placement.texel).rounded()) ?? 0 : 0
        let (width, height) = texel == nil ? (domain.width, domain.height) : (1, 1)
        return try PNGWriter(PNG(width: width, height: height, channels: lanes, isDeep: isDeep, isColor: isColor, pixelsPerMeter: density, text: text), to: folder.appending(component: name))
    }

    var full: Float { Float(isDeep ? UInt16.max : UInt16(UInt8.max)) }

    private func code(_ share: Float, at lane: Int) -> UInt16 {
        let coded = isColor && lane < 3 ? shading_srgb_encoded(share) : share
        return UInt16(exactly: (coded * full).rounded()) ?? 0
    }

    func append(_ value: SIMD4<Float>, to samples: inout [UInt16]) {
        let shares = simd_clamp(value * gain + offset, .zero, .one)
        (0..<lanes).forEach { lane in samples.append(code(shares[lane], at: lane)) }
    }

    func identity(_ value: Float, at lane: Int) -> Float {
        let share = min(1, max(0, value * gain[lane] + offset[lane]))
        let coded = Float(code(share, at: lane)) / full
        let decoded = isColor && lane < 3 ? shading_srgb_decoded(coded) : coded
        return gain[lane] == 0 ? value : ((decoded - offset[lane]) / gain[lane]).rounded()
    }
}

struct ExchangePicture: Sendable {
    enum Fit: Sendable {
        case unit
        case peak
        case span
    }

    static let level = SIMD4<Float>(0.5, 0.5, 1, 1)

    let suffix: String
    var isColor = false
    var isWhole = false
    var isDeep = false
    var isWritten = true
    var colors = Fit.unit
    var second = Fit.unit
    var weight: (suffix: String, lane: Int)? = nil
    var unfactored: (lanes: ClosedRange<Int>, usual: SIMD4<Float>)? = nil
    let pack: @Sendable (material_exchange) -> SIMD4<Float>

    static func relief(_ name: String) -> Self { Self(suffix: name, isDeep: true, second: .span) { point in SIMD4(0, point.height, 0, 1) } }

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

        mutating func take(_ sample: SIMD4<Float>) {
            let value = sample.replacing(with: 0, where: sample .!= sample)
            let endless = simd_abs(value) .>= .greatestFiniteMagnitude
            least = pointwiseMin(least, value.replacing(with: .infinity, where: endless))
            most = pointwiseMax(most, value.replacing(with: -.infinity, where: endless))
            (sum, count) = (sum + SIMD4<Double>(value), count + 1)
            isPartClear = isPartClear || value.w > 0 && value.w < 1
        }

        func range(_ lane: Int) -> ClosedRange<Float> { least[lane]...most[lane] }

        func joined(_ other: Self) -> Self {
            Self(least: pointwiseMin(least, other.least), most: pointwiseMax(most, other.most), sum: sum + other.sum, count: count + other.count, isPartClear: isPartClear || other.isPartClear)
        }
    }

    let picture: ExchangePicture
    let bounds: Bounds

    var most: SIMD4<Float> { bounds.most }
    var color: SIMD3<Float> { SIMD3(most.x, most.y, most.z) }
    var turned: SIMD3<Float> { color * 2 - 1 }
    var mean: SIMD4<Float> { SIMD4<Float>(bounds.sum / max(bounds.count, 1)) }
    var offset: SIMD4<Float> { SIMD4(0, picture.second == .span ? bounds.least.y : 0, 0, 0) }

    var isMap: Bool { picture.isWritten && (0..<4).contains(where: needsTexture) }
    var isColorful: Bool { (0..<3).contains(where: varies) }

    var scale: SIMD4<Float> {
        let whole = picture.colors == .peak && color.max() > 0 ? color.max() : 1
        let second: Float =
            switch picture.second {
            case .unit: whole
            case .peak: most.y > 0 ? most.y : 1
            case .span: varies(1) ? (most.y - bounds.least.y).finiteValue : 1
            }
        return SIMD4(whole, second, whole, 1)
    }

    func varies(_ lane: Int) -> Bool { bounds.least[lane] < bounds.most[lane] }
    func needsTexture(_ lane: Int) -> Bool { bounds.count > 0 && (varies(lane) || picture.unfactored.map { stated in stated.lanes.contains(lane) && most[lane] != stated.usual[lane] } ?? false) }
    private func stored(_ lane: Int) -> Bool { lane < 3 && picture.isColor ? isColorful : needsTexture(lane) }
    func factor(_ lane: Int) -> Float { stored(lane) ? scale[lane] : most[lane] }

    func file(of stem: String) -> PictureFile {
        let isHeld = SIMD4<Float>((0..<SIMD4<Float>.scalarCount).lazy.map { lane -> Float in stored(lane) ? 1 : 0 })
        let gain: SIMD4<Float> = picture.isWhole ? .one : isHeld / scale
        let start: SIMD4<Float> = 1 - isHeld - offset / scale * isHeld
        return PictureFile(
            name: "\(stem)_\(picture.suffix).png", lanes: varies(3) ? 4 : 3, isDeep: picture.isDeep, isColor: picture.isColor, gain: gain, offset: picture.isWhole ? .zero : start,
            texel: bounds.least == most ? most : nil)
    }
}

struct ShapeVertices: Sendable {
    private struct Corner: Hashable {
        let position: SIMD3<Float>
        let normal: SIMD3<Float>
        let coordinate: SIMD2<Float>
        var isMirrored = false
    }

    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let coordinates: [SIMD2<Float>]
    let triangles: [Int]
    private let mirrored: [Bool]

    init(_ shape: MaterialShape, over domain: MaterialProgram.Domain, isOriented: Bool = false) throws(RenderingError) {
        switch shape {
        case .sheet(let across, let down):
            try RenderingError.require(across > 0 && down > 0, .parameters)
            let repeats = SIMD2(Float(across), Float(down))
            let size: SIMD2<Float> = domain.placement.texel > 0 ? domain.extent * repeats : repeats
            let corners: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1)]
            self.init(corners.map { at in Corner(position: SIMD3((at - 0.5) * size, 0), normal: SIMD3(0, 0, 1), coordinate: at * repeats) }, isOriented: isOriented)
        case .mesh(let mesh): try self.init(mesh, isOriented: isOriented)
        }
    }

    private init(_ corners: [Corner], isOriented: Bool) {
        var held = OrderedSet<Corner>()
        triangles = stride(from: 0, to: corners.count, by: 3).flatMap { first in
            let origin = corners[first].coordinate
            let (u, v) = (corners[first + 1].coordinate - origin, corners[first + 2].coordinate - origin)
            let isMirrored = isOriented && u.x * v.y < v.x * u.y
            return corners[first..<(first + 3)].map { corner in held.append(Corner(position: corner.position, normal: corner.normal, coordinate: corner.coordinate, isMirrored: isMirrored)).index }
        }
        (positions, normals, coordinates, mirrored) = (held.map(\.position), held.map(\.normal), held.map(\.coordinate), held.map(\.isMirrored))
    }

    private init(_ mesh: MaterialScene.Mesh, isOriented: Bool) throws(RenderingError) {
        let arena = RecordArena()
        defer { extendLifetime((mesh, arena)) }
        let body = try unsafe mesh.record(in: arena)
        let triangles = unsafe Array(UnsafeBufferPointer(start: body.triangles, count: 3 * body.triangle_count))
        let stated = unsafe UnsafeBufferPointer(start: body.positions, count: body.vertex_count).map { place in SIMD3(place) }
        let normals = unsafe body.normals.map { first in unsafe UnsafeBufferPointer(start: first, count: triangles.count).map { normal in SIMD3(normal) } }
        let coordinates = unsafe body.coordinates.map { first in unsafe Array(UnsafeBufferPointer(start: first, count: triangles.count)) } ?? []
        try RenderingError.require(!coordinates.isEmpty && triangles.allSatisfy { vertex in Int(vertex) < stated.count }, .requiredInput)
        let frame = unsafe body.frame.map { frame in unsafe frame.pointee }
        let axes = frame?.axes ?? matrix_identity_float3x3
        let isMirrored = axes.determinant < 0
        let origin: SIMD3<Float> = frame.map { frame in SIMD3(frame.origin) } ?? .zero
        let places = stated.map { place in axes * place + origin }
        let turn = axes.inverse.transpose
        let facing = normals?.map { normal in turn * normal }
        try RenderingError.require(coordinates.allSatisfy(\.isFinite) && places.allSatisfy(\.isFinite) && facing?.allSatisfy { normal in simd_length(normal).isNormal } != false, .parameters)
        self.init(
            stride(from: 0, to: triangles.count, by: 3).flatMap { first -> [Corner] in
                let corners = (isMirrored ? [0, 2, 1] : [0, 1, 2]).map { corner in first + corner }
                let held = corners.map { corner in places[Int(triangles[corner])] }
                let across = simd_cross(held[1] - held[0], held[2] - held[0])
                let flat: SIMD3<Float> = simd_length(across) > 0 ? across : SIMD3(0, 0, 1)
                return zip(corners, held).map { corner, position in Corner(position: position, normal: simd_normalize(facing?[corner] ?? flat), coordinate: coordinates[corner]) }
            }, isOriented: isOriented)
    }

    var bounds: (least: SIMD3<Float>, most: SIMD3<Float>) {
        positions.reduce((SIMD3<Float>(repeating: .infinity), SIMD3<Float>(repeating: -.infinity))) { bounds, point in (simd_min(bounds.0, point), simd_max(bounds.1, point)) }
    }

    var tangents: [SIMD4<Float>] {
        let sums = stride(from: 0, to: triangles.count, by: 3).reduce(into: [SIMD3<Float>](repeating: .zero, count: positions.count)) { sums, first in
            let corners = triangles[first..<(first + 3)]
            let (own, near, far) = (triangles[first], triangles[first + 1], triangles[first + 2])
            let (u, v) = (coordinates[near] - coordinates[own], coordinates[far] - coordinates[own])
            let across: SIMD3<Float> = (positions[near] - positions[own]) * v.y - (positions[far] - positions[own]) * u.y
            let way: Float = u.x * v.y == u.y * v.x ? 0 : mirrored[own] ? -1 : 1
            corners.forEach { corner in sums[corner] += way * across }
        }
        return positions.indices.map { vertex in
            let normal = normals[vertex]
            let across = sums[vertex] - normal * simd_dot(normal, sums[vertex])
            let beside: SIMD3<Float> = abs(normal.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            return SIMD4(simd_normalize(simd_length_squared(across) > 0 ? across : simd_cross(normal, beside)), mirrored[vertex] ? -1 : 1)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    var exchangedRows: UInt64 {
        let relief: [material_property] = [.height, .coat_height, .visibility, .slope, .slope_variance, .slope_covariance, .coat_slope, .coat_slope_variance, .coat_slope_covariance]
        return MaterialMaps.surface | relief.rows
    }

    public func response(of surfaces: [shading_surface_properties], at temperature: Float) throws(RenderingError) -> (gains: [SIMD3<Float>], colors: shading_lamp_colors) {
        try RenderingError.require(temperature.isFinite && temperature >= 0, .parameters)
        let bodies = surfaces.flatMap { surface -> [Float] in
            let (light, band) = (surface.fluorescence, surface.fluorescence_band)
            return [light.x, light.y, light.z, light.w, band.x, band.y]
        }
        var (gains, colors) = ([Float](repeating: 0, count: max(1, 3 * surfaces.count)), shading_lamp_colors())
        defer { extendLifetime(self) }
        withUnsafeMutablePointer(to: &colors) { colors in
            unsafe colors.withMemoryRebound(to: Float.self, capacity: MemoryLayout<shading_lamp_colors>.stride / MemoryLayout<Float>.stride) { first in
                unsafe runtime.lamp_response(temperature, surfaces.count, bodies, &gains, first)
            }
        }
        return (surfaces.indices.map { body in SIMD3(gains[3 * body], gains[3 * body + 1], gains[3 * body + 2]) }, colors)
    }

    func daylight(_ surface: shading_surface_properties) -> packed_float3 {
        var body = surface
        defer { extendLifetime(self) }
        return unsafe surface.fluorescence.w > 0 ? runtime.daylight_read(&body) : packed_float3()
    }

    func exchanged(_ texel: material_texel) -> material_exchange { material_exchanged(texel, daylight(texel.surface)) }
}

extension Array where Element == ExchangePicture {
    func measured(with bounds: [MeasuredPicture.Bounds]) -> (pictures: [String: MeasuredPicture], maps: [MeasuredPicture]) {
        let held = Dictionary(uniqueKeysWithValues: zip(self, bounds).lazy.map { picture, bounds in (picture.suffix, MeasuredPicture(picture: picture, bounds: bounds)) })
        let shown = held.filter { _, own in own.picture.weight.map { weight in (held[weight.suffix]?.most[weight.lane] ?? 0) > 0 } ?? true }
        return (shown, shown.values.filter(\.isMap).sorted { one, other in one.picture.suffix < other.picture.suffix })
    }
}

extension MaterialBake {
    func bounds<Surface: Sendable>(
        of reads: [@Sendable (Surface) -> SIMD4<Float>], from rows: UInt64, within found: MaterialFindings, reporting report: BakeProgress?, _ lower: @escaping @Sendable (material_texel) -> Surface
    ) async throws(RenderingError) -> [MeasuredPicture.Bounds] {
        let empty = Array(repeating: MeasuredPicture.Bounds(), count: reads.count)
        let bounds = try await scan(
            reads.isEmpty ? 0 : rows, within: found, reporting: report, starting: { empty },
            { texels, _ in
                texels.lazy.filter(\.isCovered).reduce(into: empty) { held, texel in
                    let surface = lower(texel)
                    reads.indices.forEach { index in held[index].take(reads[index](surface)) }
                }
            },
            take: { bounds, parts in
                bounds.indices.forEach { index in bounds[index] = parts.reduce(bounds[index]) { held, part in held.joined(part[index]) } }
                return reads.isEmpty
            })
        return bounds.map { bounds in
            let empty = bounds.least .> bounds.most
            var values = bounds
            values.least.replace(with: 0, where: empty)
            values.most.replace(with: 0, where: empty)
            return values
        }
    }

    func write<Surface: Sendable>(
        _ pictures: [(file: PictureFile, read: @Sendable (Surface) -> SIMD4<Float>)], to folder: URL, from rows: UInt64, within found: MaterialFindings, reporting report: BakeProgress?,
        _ lower: @escaping @Sendable (material_texel) -> Surface
    ) async throws(RenderingError) {
        try await write(pictures, to: folder, from: rows, within: found, reporting: report, scratch: 0) { texels, send in texels.indices.forEach { index in send(lower(texels[index])) } }
    }

    func write<Surface: Sendable>(
        _ pictures: [(file: PictureFile, read: @Sendable (Surface) -> SIMD4<Float>)], to folder: URL, from rows: UInt64, within found: MaterialFindings, reporting report: BakeProgress?, scratch: Int,
        _ project: @escaping @Sendable (Span<material_texel>, (Surface) -> Void) -> Void
    ) async throws(RenderingError) {
        let single = pictures.compactMap { file, _ in file.texel.map { texel in (file: file, texel: texel) } }
        try await single.concurrentForEach { [domain] picture async throws(RenderingError) in
            var samples: [UInt16] = []
            picture.file.append(picture.texel, to: &samples)
            try await picture.file.opened(in: folder, over: domain).append(samples)
        }
        let files = pictures.filter { file, _ in file.texel == nil }
        let (bytes, filters) = files.reduce((0, 0)) { costs, picture in
            let file = picture.file
            let row = domain.width * file.lanes * (file.isDeep ? MemoryLayout<UInt16>.stride : MemoryLayout<UInt8>.stride)
            return (costs.0 + file.lanes * MemoryLayout<UInt16>.stride, costs.1 + 2 * row + 1)
        }
        func open() throws(RenderingError) -> [PNGWriter] { try files.map { file, _ throws(RenderingError) in try file.opened(in: folder, over: domain) } }
        _ = try await scan(files.isEmpty ? 0 : rows, within: found, writing: bytes, scratch: scratch, overhead: filters, reporting: report, starting: open) { texels, count in
            var samples = files.map { file, _ -> [UInt16] in
                var values: [UInt16] = []
                values.reserveCapacity(texels.count * file.lanes)
                return values
            }
            let copies = count / texels.count
            project(texels.span) { surface in files.indices.forEach { index in files[index].file.append(files[index].read(surface), to: &samples[index]) } }
            return copies == 1 ? samples : samples.map { pixel in Array(repeatElement(pixel, count: copies).joined()) }
        } take: { writers, parts async throws(RenderingError) in
            try await writers.indices.concurrentForEach { [writers] index async throws(RenderingError) in
                try await parts.async.forEach { part async throws(RenderingError) in try await writers[index].append(part[index]) }
            }
            return false
        }
    }
}

extension MaterialLibrary {
    @concurrent public func domain(
        over mesh: MaterialScene.Mesh, texels: SIMD2<Int>, padding: Int = 8, tile: SIMD2<Float> = .zero, slot: UInt32 = .max
    ) async throws(RenderingError) -> MaterialProgram.Domain {
        try RenderingError.checkCancellation()
        _ = try requiredDevice
        let arena = RecordArena()
        defer { extendLifetime((self, mesh, arena)) }
        let body = try unsafe mesh.record(in: arena)
        let raster = try mesh_raster(slot: slot, corner: tile, width: UInt32(whole: texels.x, at: "width"), height: UInt32(whole: texels.y, at: "height"), reach: UInt32(whole: padding, at: "padding"))
        let atlas = try unsafe made { atlas, error in unsafe runtime.atlas_create(handle, arena.value(body), arena.value(raster), atlas, error) }
        defer { unsafe runtime.atlas_destroy(atlas) }
        let laid = unsafe runtime.atlas_domain_read(atlas)
        return unsafe MaterialProgram.Domain(
            placement: laid.placement, width: texels.x, height: texels.y, positions: laid.positions?.takeUnretainedValue(), charts: laid.charts?.takeUnretainedValue(),
            continuations: Array(UnsafeBufferPointer(start: laid.continuations, count: laid.continuation_count)), across: laid.across, down: laid.down, padding: Int(laid.padding))
    }
}
