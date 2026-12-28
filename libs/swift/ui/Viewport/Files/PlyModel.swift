internal import Algorithms
internal import Foundation
internal import Materials
internal import Rendering
internal import ShadingLayout
internal import SwiftPLY
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct PlyScan {
    private static let longestHeader = 1 << 20
    private static let shape = ["x", "y", "z", "opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3", "f_dc_0", "f_dc_1", "f_dc_2"]

    let file: ModelFile
    let texture: String?
    let vertices: PLYReader.Element
    let faces: PLYReader.Element?
    let strange: [String]
    private let reader: PLYReader

    init(_ file: ModelFile) throws(RenderingError) {
        let (data, header) = try Self.readable(file)
        texture = header.split(whereSeparator: \.isNewline).firstNonNil { line in
            line.hasPrefix("comment TextureFile ") ? line.dropFirst("comment TextureFile ".count).trimmingCharacters(in: .whitespaces) : nil
        }
        let reader = try RenderingError.bridging(as: { error in file.refusal("cannot be read: \(error.localizedDescription)") }) { try PLYReader(data: data) }
        let faces = reader.elements.first { element in element.name == "face" && element.count > 0 }
        switch reader.elements.first(where: { element in element.name == "vertex" && element.count > 0 }) {
        case nil: throw file.refusal(.absent, "holds no vertices")
        case let vertices?:
            let short = [vertices, faces].compactMap(\.self).first { element in reader.maximumRecordCount(of: element) < element.count }
            switch short {
            case let element?: throw file.refusal("states \(element.count) rows of \(element.name) and has room for \(reader.maximumRecordCount(of: element))")
            case nil: (self.file, self.reader, self.vertices, self.faces) = (file, reader, vertices, faces)
            }
        }
        strange = reader.elements.filter { element in element.count > 0 && !["vertex", "face"].contains(element.name) }.map(\.name)
    }

    private static func readable(_ file: ModelFile) throws(RenderingError) -> (data: Data, header: String) {
        let data = try file.contents()
        let end = data.range(of: Data("end_header".utf8), in: data.startIndex..<min(data.endIndex, data.startIndex + longestHeader))?.upperBound
        return switch (data.starts(with: Data("ply".utf8)), end) {
        case (true, let end?):
            data[..<end].allSatisfy { letter in letter < 0x80 }
                ? (data, String(decoding: data[..<end], as: UTF8.self))
                : (Data(data[..<end].map { letter in letter < 0x80 ? letter : UInt8(ascii: "_") }) + data[end...], String(decoding: data[..<end], as: UTF8.self))
        case (_, _): throw file.refusal("does not start with the header of a PLY")
        }
    }

    // --- [COLUMNS]

    private func holds(_ names: [String]) -> Bool { names.allSatisfy { name in kind(of: name) != nil } }

    private func kind(of name: String) -> PLYReader.PropertyType? {
        switch vertices.properties.first(where: { property in property.name == name })?.kind {
        case .scalar(let type)?: type
        case .list?, nil: nil
        }
    }

    private func list(_ names: [String]) -> (name: String, count: PLYReader.PropertyType, item: PLYReader.PropertyType)? {
        faces?.properties.firstNonNil { property in
            switch property.kind {
            case .list(let count, let item) where names.contains(property.name): (property.name, count, item)
            case .list, .scalar: nil
            }
        }
    }

    @unsafe private func read(_ fields: [PLYStructureDefinition.Field], of element: PLYReader.Element, into bytes: UnsafeMutableRawBufferPointer) throws(RenderingError) {
        let read = try RenderingError.bridging(as: { error in file.refusal(at: element.name, "cannot be read: \(error.localizedDescription)") }) {
            try unsafe reader.read(element: element, into: bytes, definition: PLYStructureDefinition(stride: bytes.count / element.count, fields: fields))
        }
        switch read == element.count {
        case true: ()
        case false: throw file.refusal(at: element.name, "ends after \(read) of its \(element.count) rows of \(element.name)")
        }
    }

    private static func fields(_ names: [String], as type: PLYReader.PropertyType) -> [PLYStructureDefinition.Field] {
        names.enumerated().map { lane, name in PLYStructureDefinition.Field(propertyName: name, type: type, offset: lane * type.size) }
    }

    private func numbers(_ names: [String]) throws(RenderingError) -> [Float] {
        var held = [Float](repeating: 0, count: names.count * vertices.count)
        try held.withUnsafeMutableBufferPointer { rows throws(RenderingError) in try unsafe read(Self.fields(names, as: .float), of: vertices, into: UnsafeMutableRawBufferPointer(rows)) }
        return held
    }

    private func places() throws(RenderingError) -> [Double] {
        var held = [Double](repeating: 0, count: 3 * vertices.count)
        try held.withUnsafeMutableBufferPointer { rows throws(RenderingError) in try unsafe read(Self.fields(["x", "y", "z"], as: .double), of: vertices, into: UnsafeMutableRawBufferPointer(rows)) }
        return held
    }

    private var colorNames: [String]? { [["red", "green", "blue"], ["diffuse_red", "diffuse_green", "diffuse_blue"], ["r", "g", "b"]].first(where: holds) }

    private func colors() throws(RenderingError) -> (@Sendable (Int) -> SIMD4<Float>)? {
        try colorNames.map { names throws(RenderingError) in
            let isWhole = holds(["alpha"])
            let (lanes, held) = (isWhole ? 4 : 3, try numbers(names + (isWhole ? ["alpha"] : [])))
            let most: Float =
                switch kind(of: names[0]) {
                case .uchar?: 255
                case .ushort?: 65_535
                case .some, nil: 1
                }
            let decoded = (0...255).map { level in (Float(level) / 255).decodedSRGB }
            return { row in
                let color = SIMD3(held[lanes * row], held[lanes * row + 1], held[lanes * row + 2])
                func light(_ level: Float) -> Float { most == 255 && (0...255).contains(level) ? decoded[Int(level)] : (level / most).decodedSRGB }
                return SIMD4(light(color.x), light(color.y), light(color.z), isWhole ? held[lanes * row + 3] / most : 1)
            }
        }
    }

    // --- [SURFACES]

    func surface() async throws(RenderingError) -> SurfaceMesh? {
        let (count, corners) = (vertices.count, 3 * (faces?.count ?? 0))
        let (hasNormals, coordinates) = (holds(["nx", "ny", "nz"]), list(["texcoord"]))
        switch (faces, list(["vertex_indices", "vertex_index"])) {
        case (let faces?, let indices?):
            let storage = try MeshStorage(
                [.positions: count, .triangles: corners, .normals: hasNormals ? count : 0, .coordinates: coordinates == nil ? 0 : corners, .colors: colorNames == nil ? 0 : count], on: file.device)
            let type: PLYReader.PropertyType = indices.item == .int ? .int : .uint
            let isEven = Result { () throws(RenderingError) in
                try unsafe read(
                    [.init(propertyName: indices.name, type: type, offset: 0, list: .init(countType: indices.count, length: 3))], of: faces,
                    into: UnsafeMutableRawBufferPointer(storage.rows(.triangles, as: UInt32.self)))
                switch coordinates {
                case let map?:
                    try unsafe read(
                        [.init(propertyName: map.name, type: .float, offset: 0, list: .init(countType: map.count, length: 6))], of: faces,
                        into: UnsafeMutableRawBufferPointer(storage.rows(.coordinates, as: SIMD2<Float>.self)))
                case nil: ()
                }
            }
            switch isEven {
            case .failure: return nil
            case .success:
                await file.progress?(0.3)
                try RenderingError.checkCancellation()
                let origin = try write(to: storage, hasNormals: hasNormals)
                await file.progress?(0.6)
                try RenderingError.checkCancellation()
                return try file.named(file.title) { () throws(RenderingError) in
                    try SurfaceMesh(storage, from: origin, byVertex: [hasNormals ? .normals : [], colorNames == nil ? [] : .colors], isOutlined: corners / 3 < file.assumed.mostOutlined)
                }
            }
        case (_, _): return nil
        }
    }

    private func write(to storage: MeshStorage, hasNormals: Bool) throws(RenderingError) -> SIMD3<Double> {
        switch hasNormals {
        case true: try unsafe read(Self.fields(["nx", "ny", "nz"], as: .float), of: vertices, into: UnsafeMutableRawBufferPointer(storage.rows(.normals, as: packed_float3.self)))
        case false: ()
        }
        switch try colors() {
        case let color?: storage.write((0..<vertices.count).lazy.map { row in SIMD4<Float16>(color(row)) }, to: .colors)
        case nil: ()
        }
        switch kind(of: "x") {
        case .double?:
            let held = try places()
            let origin = BoundingBox((0..<vertices.count).lazy.map { row in Self.place(row, in: held) }).center
            storage.write((0..<vertices.count).lazy.map { row in packed_float3(SIMD3<Float>(Self.place(row, in: held) - origin)) }, to: .positions)
            return origin
        case .some, nil:
            try unsafe read(Self.fields(["x", "y", "z"], as: .float), of: vertices, into: UnsafeMutableRawBufferPointer(storage.rows(.positions, as: packed_float3.self)))
            return .zero
        }
    }

    private static func place(_ row: Int, in places: [Double]) -> SIMD3<Double> { SIMD3(places[3 * row], places[3 * row + 1], places[3 * row + 2]) }

    func polygons() throws(RenderingError) -> PolygonMesh {
        let place = faces?.properties.firstIndex { property in property.name == list(["vertex_indices", "vertex_index"])?.name }
        var (counts, corners): ([Int32], [UInt32]) = ([], [])
        switch (faces, place) {
        case (let faces?, let place?):
            try RenderingError.bridging(as: { error in file.refusal(at: "face", "cannot be read: \(error.localizedDescription)") }) {
                try reader.readValues(element: faces) { values in
                    let rows = values[place]?.rows ?? []
                    counts.append(Int32(clamping: rows.count))
                    corners += rows
                }
            }
        case (_, _): throw file.refusal(.absent, at: "face", "names no vertices in its faces")
        }
        let held = try places()
        let normals = try holds(["nx", "ny", "nz"]) ? numbers(["nx", "ny", "nz"]) : []
        let facing: [SIMD3<Float>] = stride(from: 0, to: normals.count, by: 3).map { first in SIMD3(normals[first], normals[first + 1], normals[first + 2]) }
        var mesh = PolygonMesh(name: file.title, positions: .double((0..<vertices.count).map { row in Self.place(row, in: held) }), counts: counts, corners: corners)
        mesh.normals = facing.isEmpty ? nil : PolygonMesh.Column(values: facing, rate: .vertex)
        mesh.colors = try colors().map { color in PolygonMesh.Column(values: (0..<vertices.count).map(color), rate: .vertex) }
        return mesh
    }

    // --- [CLOUDS]

    var isSplats: Bool { holds(Self.shape) }

    func points(turned turn: simd_double4x4) throws(RenderingError) -> PointRows {
        let held = try places()
        return PointRows(
            places: (0..<vertices.count).map { row in simd_make_double3(turn * SIMD4(Self.place(row, in: held), 1)) },
            colors: try colors().map { color in (0..<vertices.count).map { row in simd_make_float3(color(row)) } } ?? [])
    }

    func splats(turned turn: simd_double4x4) async throws(RenderingError) -> (cloud: SplatCloud, isEven: Bool) {
        let scale = simd_length(simd_make_double3(turn.columns.0))
        let axes = simd_float3x3(columns: (SIMD3<Float>(simd_make_double3(turn.columns.0)), SIMD3<Float>(simd_make_double3(turn.columns.1)), SIMD3<Float>(simd_make_double3(turn.columns.2))))
        let isTurned = simd_length(simd_make_double3(turn.columns.2) / scale - SIMD3(0, 0, 1)) > 1e-6
        let stated = sequence(first: 0) { index in index + 1 }.prefix { index in kind(of: "f_rest_\(index)") != nil }.count
        let degree: SplatCloud.Degree = isTurned ? .constant : [9: SplatCloud.Degree.linear, 24: .quadratic, 45: .cubic][stated] ?? .constant
        let (rest, lanes) = (degree.coefficients - 1, Self.shape.count + 3 * (degree.coefficients - 1))
        let held = try numbers(Self.shape + (0..<(3 * rest)).map { index in "f_rest_\(index)" })
        await file.progress?(0.5)
        @Sendable func lane(_ first: Int, of row: Int) -> SIMD3<Float> { SIMD3(held[lanes * row + first], held[lanes * row + first + 1], held[lanes * row + first + 2]) }
        let bounds = BoundingBox((0..<vertices.count).lazy.map { row in SIMD3<Double>(lane(0, of: row)) }).transformed(by: turn)
        let origin = bounds.center
        let cloud = try await file.splats(vertices.count, degree: degree, from: origin, within: bounds) { range in
            (
                range.map { row in
                    let place = simd_make_double3(turn * SIMD4(SIMD3<Double>(lane(0, of: row)), 1))
                    let turned = simd_float3x3(simd_normalize(simd_quatf(ix: held[lanes * row + 8], iy: held[lanes * row + 9], iz: held[lanes * row + 10], r: held[lanes * row + 7])))
                    let size = lane(4, of: row)
                    let sized = simd_float3x3(diagonal: SIMD3<Float>(exp(size.x), exp(size.y), exp(size.z)))
                    let share: Float = 1 / (1 + exp(-held[lanes * row + 3]))
                    return SplatCloud.Splat(center: SIMD3<Float>(place - origin), opacity: share, axes: axes * turned * sized)
                },
                range.flatMap { row in
                    let color: SIMD3<Float> = lane(11, of: row) * SplatCloud.Harmonic.evenShare + 0.5
                    let (below, above) = ((color - 0.01).decodedSRGB, (color + 0.01).decodedSRGB)
                    let slope: SIMD3<Float> = (above - below) / 0.02
                    let others = (0..<rest).map { index in
                        let first = lanes * row + 14 + index
                        return SplatCloud.Harmonic(slope * SIMD3<Float>(held[first], held[first + rest], held[first + 2 * rest]))
                    }
                    return [SplatCloud.Harmonic(even: color.decodedSRGB)] + others
                }
            )
        }
        return (cloud, stated == 3 * rest)
    }
}

extension PLYReader.PropertyValue {
    fileprivate var rows: [UInt32] {
        switch self {
        case .list(let items): items.map(\.index)
        case .char, .uchar, .short, .ushort, .int, .uint, .float, .double: []
        }
    }

    private var index: UInt32 {
        switch self {
        case .char(let value): UInt32(exactly: value) ?? .max
        case .uchar(let value): UInt32(value)
        case .short(let value): UInt32(exactly: value) ?? .max
        case .ushort(let value): UInt32(value)
        case .int(let value): UInt32(exactly: value) ?? .max
        case .uint(let value): value
        case .float, .double, .list: .max
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelFile {
    func ply() async throws(RenderingError) -> ModelImport {
        let scan = try PlyScan(self)
        var assembly = try ModelAssembly(self, up: assumed.up ?? SIMD3(0, 0, 1), meters: nil)
        assembly.losses += scan.strange.map { element in .shape(title, kind: element) }
        let look = scan.texture == nil ? ModelAssembly.Look.plain : .material("scan")
        switch (scan.faces, scan.isSplats) {
        case (nil, true):
            let (cloud, isWhole) = try await scan.splats(turned: assembly.turn)
            assembly.losses += isWhole ? [] : [.attribute("colors that change with the side they are seen from", of: title)]
            assembly.place(ModelCloud(cloud, name: title, group: assembly.root))
        case (nil, false): assembly.place(try await cloud(scan.points(turned: assembly.turn), named: title, in: assembly.root))
        case (.some, _):
            switch try await scan.surface() {
            case let mesh?: assembly.place(mesh, named: title, in: assembly.root, wearing: [look])
            case nil:
                try await meshes([0], in: &assembly) { _ throws(RenderingError) in try scan.polygons() }.values.forEach { mesh in assembly.place(mesh, named: title, in: assembly.root, wearing: [look])
                }
            }
        }
        let graphs = scan.texture.map { texture in SurfaceGraph.surfaces(ofMTL: "newmtl scan\nmap_Kd \(texture)") } ?? []
        return try await assembly.finished(graphs, in: PictureFolder(of: url))
    }
}
