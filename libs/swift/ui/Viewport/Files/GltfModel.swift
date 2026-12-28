internal import Algorithms
internal import Encoding
internal import Foundation
internal import Materials
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private enum GltfNumber: Int {
    case int8 = 5120
    case uint8 = 5121
    case int16 = 5122
    case uint16 = 5123
    case uint32 = 5125
    case float32 = 5126

    var size: Int {
        switch self {
        case .int8, .uint8: 1
        case .int16, .uint16: 2
        case .uint32, .float32: 4
        }
    }

    @unsafe func value(in bytes: UnsafeRawBufferPointer, at place: Int, isShare: Bool) -> Float {
        func share(_ number: some BinaryInteger, _ most: Float) -> Float { isShare ? max(Float(number) / most, -1) : Float(number) }
        return switch self {
        case .int8: share(unsafe Int8(bitPattern: bytes[place]), 127)
        case .uint8: share(unsafe bytes[place], 255)
        case .int16: share(unsafe Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: Int16.self)), 32_767)
        case .uint16: share(unsafe UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt16.self)), 65_535)
        case .uint32: share(unsafe UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)), Float(UInt32.max))
        case .float32: unsafe Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)))
        }
    }

    @unsafe func index(in bytes: UnsafeRawBufferPointer, at place: Int) -> UInt32 {
        switch self {
        case .uint8: unsafe UInt32(bytes[place])
        case .uint16: unsafe UInt32(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt16.self)))
        case .uint32: unsafe UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self))
        case .int8, .int16, .float32: .max
        }
    }
}

private struct GltfRows {
    let count: Int
    let lanes: Int
    let kind: GltfNumber
    let isShare: Bool
    let bytes: Data
    let start: Int
    let stride: Int

    func numbers() -> [Float] {
        switch bytes.isEmpty {
        case true: [Float](repeating: 0, count: count * lanes)
        case false:
            unsafe bytes.withUnsafeBytes { bytes in
                (0..<(count * lanes)).map { place in unsafe kind.value(in: bytes, at: start + place / lanes * stride + place % lanes * kind.size, isShare: isShare) }
            }
        }
    }

    func indices() -> [UInt32] {
        switch bytes.isEmpty {
        case true: [UInt32](repeating: 0, count: count)
        case false: unsafe bytes.withUnsafeBytes { bytes in (0..<count).map { row in unsafe kind.index(in: bytes, at: start + row * stride) } }
        }
    }
}

private struct GltfModel {
    private enum Mode: Int {
        case points
        case lines
        case lineLoop
        case lineStrip
        case triangles
        case triangleStrip
        case triangleFan
    }

    private static let read: Set<String> = [
        "KHR_mesh_quantization", "KHR_texture_transform", "KHR_lights_punctual", "KHR_materials_variants", "EXT_mesh_gpu_instancing", "EXT_texture_webp", "KHR_xmp_json_ld", "KHR_node_visibility"
    ]
    private static let longestRow = 1 << 16
    private static let lanes = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4]

    let file: ModelFile
    let document: GltfDocument

    // --- [ACCESSORS]

    private func rows(_ index: Int, of place: String) throws(RenderingError) -> GltfRows {
        let stated = document.root["accessors"].rows.at(index)
        let (count, lanes) = (stated?["count"]?.whole ?? -1, stated?["type"]?.string.flatMap { type in Self.lanes[type] })
        switch (stated, lanes, stated?["componentType"]?.whole.flatMap(GltfNumber.init(rawValue:))) {
        case (let stated?, let lanes?, let kind?) where (0...Int(Int32.max)).contains(count):
            let view = stated["bufferView"]?.whole
            let bytes = try view.map { view throws(RenderingError) in try document.bytes(ofView: view) } ?? Data()
            let start = stated["byteOffset"]?.whole ?? 0
            let stride = view.flatMap { view in document.root["bufferViews"].rows.at(view)?["byteStride"]?.whole } ?? lanes * kind.size
            let own = lanes * kind.size
            let isLaid = (0...bytes.count).contains(start) && (own..<Self.longestRow).contains(stride)
            let isHeld = view == nil ? count * lanes <= file.device.maxBufferLength / 4 : count == 0 || isLaid && start + (count - 1) * stride + own <= bytes.count
            return switch isHeld {
            case true: GltfRows(count: count, lanes: lanes, kind: kind, isShare: stated["normalized"] == .bool(true), bytes: bytes, start: start, stride: stride)
            case false: throw file.refusal(at: place, "states \(count) rows in \(place) and does not have them")
            }
        case (_, _, _): throw file.refusal(at: place, "holds no readable numbers in \(place)")
        }
    }

    private func numbers(_ index: Int, of place: String) throws(RenderingError) -> (lanes: Int, values: [Float]) {
        let rows = try rows(index, of: place)
        let values = rows.numbers()
        switch document.root["accessors"].rows.at(index)?["sparse"] {
        case nil: return (rows.lanes, values)
        case let sparse?:
            let (count, kind) = (sparse["count"]?.whole ?? 0, sparse["indices"]?["componentType"]?.whole.flatMap(GltfNumber.init(rawValue:)) ?? .uint32)
            func part(_ name: String, kind: GltfNumber, lanes: Int) throws(RenderingError) -> GltfRows {
                let (view, start) = (sparse[name]?["bufferView"]?.whole ?? -1, sparse[name]?["byteOffset"]?.whole ?? 0)
                let bytes = try document.bytes(ofView: view)
                return switch count >= 0 && count <= rows.count && start >= 0 && start <= bytes.count - count * lanes * kind.size {
                case true: GltfRows(count: count, lanes: lanes, kind: kind, isShare: rows.isShare, bytes: bytes, start: start, stride: lanes * kind.size)
                case false: throw file.refusal(at: place, "states \(count) replaced rows in \(place) and does not have them")
                }
            }
            let (places, replaced) = (try part("indices", kind: kind, lanes: 1).indices(), try part("values", kind: rows.kind, lanes: rows.lanes).numbers())
            return (
                rows.lanes,
                zip(places, replaced.chunks(ofCount: rows.lanes)).filter { place, _ in Int(place) < rows.count }.reduce(into: values) { values, row in
                    values.replaceSubrange((Int(row.0) * rows.lanes)..<((Int(row.0) + 1) * rows.lanes), with: row.1)
                }
            )
        }
    }

    private func vectors(_ index: Int, of place: String) throws(RenderingError) -> [SIMD3<Float>] {
        let (lanes, values) = try numbers(index, of: place)
        return lanes < 3 ? [] : (0..<(values.count / lanes)).map { row in SIMD3(values[lanes * row], values[lanes * row + 1], values[lanes * row + 2]) }
    }

    // --- [MESHES]

    func mesh(_ index: Int) throws(RenderingError) -> PolygonMesh {
        let stated = document.root["meshes"].rows.at(index)
        let name = stated?["name"]?.string ?? "mesh \(index)"
        let primitives = stated?["primitives"].rows ?? []
        let parts = try primitives.enumerated().map { slot, primitive throws(RenderingError) in try part(primitive, as: UInt32(slot), of: name) }
        return PolygonMesh.joined(parts, named: name)
    }

    private func part(_ primitive: JSONValue, as slot: UInt32, of name: String) throws(RenderingError) -> PolygonMesh {
        let attributes = primitive["attributes"]
        func column<Value: BitwiseCopyable & Sendable>(_ key: String, _ value: (Int, [Float], Int) -> Value) throws(RenderingError) -> PolygonMesh.Column<Value>? {
            try attributes?[key]?.whole.map { index throws(RenderingError) in
                let (lanes, values) = try numbers(index, of: "\(name).\(key)")
                return PolygonMesh.Column(values: (0..<(values.count / lanes)).map { row in value(lanes * row, values, lanes) }, rate: .vertex)
            }
        }
        let places = try attributes?["POSITION"]?.whole.map { index throws(RenderingError) in try vectors(index, of: "\(name).POSITION") } ?? []
        let corners = try primitive["indices"]?.whole.map { index throws(RenderingError) in try rows(index, of: "\(name).indices").indices() } ?? Array(0..<UInt32(places.count))
        let (triangles, lines) = Self.faces(corners, as: Mode(rawValue: primitive["mode"]?.whole ?? 4) ?? .triangles)
        let normals: PolygonMesh.Column<SIMD3<Float>>? = try column("NORMAL") { start, values, lanes in lanes < 3 ? .zero : SIMD3(values[start], values[start + 1], values[start + 2]) }
        let coordinates: PolygonMesh.Column<SIMD2<Float>>? = try column("TEXCOORD_0") { start, values, lanes in lanes < 2 ? .zero : SIMD2(values[start], 1 - values[start + 1]) }
        let colors: PolygonMesh.Column<SIMD4<Float>>? = try column("COLOR_0") { start, values, lanes in
            lanes < 3 ? .one : SIMD4(values[start], values[start + 1], values[start + 2], lanes > 3 ? values[start + 3] : 1)
        }
        return PolygonMesh(
            name: name, positions: .single(places), corners: triangles, normals: normals, coordinates: coordinates, colors: colors, slots: [UInt32](repeating: slot, count: triangles.count / 3),
            lines: lines)
    }

    private static func faces(_ corners: [UInt32], as mode: Mode) -> (triangles: [UInt32], lines: [SIMD2<UInt32>]) {
        switch mode {
        case .points: ([], [])
        case .lines: ([], corners.chunks(ofCount: 2).filter { ends in ends.count == 2 }.map { ends in SIMD2(ends[ends.startIndex], ends[ends.startIndex + 1]) })
        case .lineLoop: ([], (corners + corners.prefix(1)).adjacentPairs().map { one, other in SIMD2(one, other) })
        case .lineStrip: ([], corners.adjacentPairs().map { one, other in SIMD2(one, other) })
        case .triangles: (Array(corners.prefix(corners.count / 3 * 3)), [])
        case .triangleStrip:
            (
                (0..<max(0, corners.count - 2)).flatMap { first in
                    first.isMultiple(of: 2) ? [corners[first], corners[first + 1], corners[first + 2]] : [corners[first + 1], corners[first], corners[first + 2]]
                }, []
            )
        case .triangleFan: ((1..<max(1, corners.count - 1)).flatMap { first in [corners[0], corners[first], corners[first + 1]] }, [])
        }
    }

    func looks(of mesh: Int) -> [ModelAssembly.Look] {
        (document.root["meshes"].rows.at(mesh)?["primitives"].rows ?? []).map { primitive in primitive["material"]?.whole.map { material in ModelAssembly.Look.material(String(material)) } ?? .plain }
    }

    // --- [NODES]

    func place(in assembly: inout ModelAssembly) throws(RenderingError) -> [(mesh: Int, name: String, group: ModelGroup.ID, transforms: [simd_double4x4], isHidden: Bool)] {
        let nodes = document.root["nodes"].rows
        let named = document.root["scenes"].rows.at(document.root["scene"]?.whole ?? 0)?["nodes"].rows.compactMap(\.whole)
        let below = Set(nodes.flatMap { node in node["children"].rows.compactMap(\.whole) })
        var waiting = (named ?? nodes.indices.filter { node in !below.contains(node) }).reversed().map { node in
            (node: node, group: assembly.root, transform: matrix_identity_double4x4, isHidden: false)
        }
        var (seen, placed): (Set<Int>, [(mesh: Int, name: String, group: ModelGroup.ID, transforms: [simd_double4x4], isHidden: Bool)]) = ([], [])
        while let visit = waiting.popLast() {
            switch (nodes.at(visit.node), seen.insert(visit.node).inserted) {
            case (let node?, true):
                let (children, mesh) = (node["children"].rows.compactMap(\.whole), node["mesh"]?.whole)
                let name = node["name"]?.string ?? mesh.flatMap { mesh in document.root["meshes"].rows.at(mesh)?["name"]?.string } ?? "node \(visit.node)"
                let transform = visit.transform * node.transform
                let isHidden = visit.isHidden || node["extensions"]?["KHR_node_visibility"]?["visible"] == .bool(false)
                let group = children.isEmpty ? visit.group : assembly.group(name, in: visit.group)
                let stands =
                    try node["extensions"]?["EXT_mesh_gpu_instancing"]?["attributes"].map { attributes throws(RenderingError) in try copies(attributes, of: name) } ?? [matrix_identity_double4x4]
                placed += mesh.map { mesh in [(mesh: mesh, name: name, group: group, transforms: stands.map { stand in transform * stand }, isHidden: isHidden)] } ?? []
                assembly.losses += node["camera"] == nil ? [] : [.camera(name)]
                assembly.losses += node["extensions"]?["KHR_lights_punctual"] == nil ? [] : [.light(name)]
                assembly.losses += node["skin"] == nil ? [] : [.attribute("skin", of: name)]
                waiting.append(contentsOf: children.reversed().map { child in (node: child, group: group, transform: transform, isHidden: isHidden) })
            case (nil, _): throw file.refusal(at: "nodes", "names a node \(visit.node) that it does not have")
            case (.some, false): throw file.refusal(.circular, at: "nodes", "places its node \(visit.node) twice")
            }
        }
        return placed
    }

    private func copies(_ attributes: JSONValue, of name: String) throws(RenderingError) -> [simd_double4x4] {
        func column(_ key: String) throws(RenderingError) -> (lanes: Int, values: [Float])? {
            try attributes[key]?.whole.map { index throws(RenderingError) in try numbers(index, of: "\(name).\(key)") }
        }
        let (moves, turns, scales) = (try column("TRANSLATION"), try column("ROTATION"), try column("SCALE"))
        let count = [moves, turns, scales].compactMap(\.self).map { column in column.values.count / column.lanes }.min() ?? 0
        try RenderingError.require(count <= ModelFile.mostPlaced, .capacity(count, limit: ModelFile.mostPlaced))
        func row(_ column: (lanes: Int, values: [Float])?, _ copy: Int, _ lanes: Int) -> [Double]? {
            column.flatMap { column in column.lanes < lanes ? nil : (0..<lanes).map { lane in Double(column.values[copy * column.lanes + lane]) } }
        }
        return (0..<count).map { copy in simd_double4x4(moving: row(moves, copy, 3), turning: row(turns, copy, 4), scaling: row(scales, copy, 3)) }
    }

    func check(_ assembly: inout ModelAssembly) throws(RenderingError) {
        let root = document.root
        func names(_ member: String) -> [String] { root[member].rows.compactMap(\.string).filter { name in !name.hasPrefix("KHR_materials_") && !Self.read.contains(name) } }
        switch names("extensionsRequired").first {
        case let name?: throw file.refusal(.unsupported, at: name, "is written with \(name), which is not read here")
        case nil: ()
        }
        assembly.losses += names("extensionsUsed").map(ModelImport.Loss.feature)
        assembly.losses += root["animations"].rows.enumerated().map { index, animation in .animation(animation["name"]?.string ?? "animation \(index)") }
        assembly.losses += root["meshes"].rows.enumerated().flatMap { index, mesh -> [ModelImport.Loss] in
            let (name, primitives) = (mesh["name"]?.string ?? "mesh \(index)", mesh["primitives"].rows)
            let points: [ModelImport.Loss] = primitives.contains { primitive in primitive["mode"]?.whole == 0 } ? [.shape(name, kind: "points")] : []
            return points + (primitives.contains { primitive in !primitive["targets"].rows.isEmpty } ? [.attribute("morph targets", of: name)] : [])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelFile {
    func gltf() async throws(RenderingError) -> ModelImport {
        let model = GltfModel(file: self, document: try GltfDocument(contentsOf: url))
        var assembly = try ModelAssembly(self, up: SIMD3(0, 1, 0), meters: 1)
        try model.check(&assembly)
        let placed = try model.place(in: &assembly)
        let meshes = try await meshes(Array(placed.map(\.mesh).uniqued()), in: &assembly) { mesh throws(RenderingError) in try model.mesh(mesh) }
        placed.compactMap { row in meshes[row.mesh].map { mesh in (row: row, mesh: mesh, looks: model.looks(of: row.mesh)) } }.forEach { row, mesh, looks in
            row.transforms.forEach { transform in assembly.place(mesh, named: row.name, in: row.group, at: transform, wearing: looks, isHidden: row.isHidden) }
        }
        let worn = Set(assembly.addresses.compactMap { address in Int(address) })
        return try await assembly.finished(model.document.surfaces(at: worn), in: model.document.pictures)
    }
}

extension PolygonMesh {
    fileprivate static func joined(_ parts: [Self], named name: String) -> Self {
        let starts = parts.map(\.positions.count).reductions(0, +)
        func joined<Value: BitwiseCopyable & Sendable>(_ column: KeyPath<Self, Column<Value>?>, _ absent: Value) -> Column<Value>? {
            parts.allSatisfy { part in part[keyPath: column] == nil }
                ? nil : Column(values: parts.flatMap { part in part[keyPath: column]?.values ?? [Value](repeating: absent, count: part.positions.count) }, rate: .vertex)
        }
        func moved<Row>(_ rows: KeyPath<Self, [Row]>, _ move: (Row, UInt32) -> Row) -> [Row] {
            zip(parts, starts).flatMap { part, start in part[keyPath: rows].map { row in move(row, UInt32(clamping: start)) } }
        }
        return Self(
            name: name, positions: .single(parts.flatMap { part in part.places }),
            corners: moved(\.corners) { corner, start in corner.addingReportingOverflow(start).overflow ? .max : corner + start }, normals: joined(\.normals, .zero),
            coordinates: joined(\.coordinates, .zero), colors: joined(\.colors, .one), slots: parts.flatMap(\.slots), lines: moved(\.lines) { line, start in line &+ start })
    }

    private var places: [SIMD3<Float>] {
        switch positions {
        case .single(let places): places
        case .double(let places): places.map { place in SIMD3<Float>(place) }
        }
    }
}

extension simd_double4x4 {
    fileprivate init(moving move: [Double]?, turning turn: [Double]?, scaling scale: [Double]?) {
        let turned = turn.map { turn in simd_double4x4(simd_normalize(simd_quatd(ix: turn[0], iy: turn[1], iz: turn[2], r: turn[3]))) } ?? matrix_identity_double4x4
        let sized = scale.map { scale in simd_double4x4(diagonal: SIMD4(scale[0], scale[1], scale[2], 1)) } ?? matrix_identity_double4x4
        self = turned * sized
        columns.3 = move.map { move in SIMD4(move[0], move[1], move[2], 1) } ?? columns.3
    }
}

extension JSONValue {
    fileprivate var whole: Int? { double.flatMap { number in Int(exactly: number) } }

    private func numbers(_ key: String, _ count: Int) -> [Double]? { self[key]?.array.flatMap { rows in rows.count == count ? rows.map { row in row.double ?? .nan } : nil } }

    fileprivate var transform: simd_double4x4 {
        numbers("matrix", 16).map { held in simd_double4x4(columns: (SIMD4(held[0..<4]), SIMD4(held[4..<8]), SIMD4(held[8..<12]), SIMD4(held[12..<16]))) }
            ?? simd_double4x4(moving: numbers("translation", 3), turning: numbers("rotation", 4), scaling: numbers("scale", 3))
    }
}

extension JSONValue? { fileprivate var rows: [JSONValue] { self?.array ?? [] } }

extension Array { fileprivate func at(_ index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }
