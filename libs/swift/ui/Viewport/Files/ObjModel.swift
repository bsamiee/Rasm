internal import Algorithms
internal import Concurrency
internal import Foundation
internal import Materials
internal import OrderedCollections
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct ObjCounts {
    var places = 0
    var colored = 0
    var coordinates = 0
    var normals = 0

    static func + (one: Self, other: Self) -> Self {
        Self(places: one.places + other.places, colored: one.colored + other.colored, coordinates: one.coordinates + other.coordinates, normals: one.normals + other.normals)
    }
}

private struct ObjFaces {
    var counts: [Int32] = []
    var corners: [UInt32] = []
    var coordinates: [Int32] = []
    var normals: [Int32] = []
    var lines: [SIMD2<UInt32>] = []

    mutating func append(_ other: Self) {
        counts += other.counts
        corners += other.corners
        coordinates += other.coordinates
        normals += other.normals
        lines += other.lines
    }
}

private struct ObjRun {
    var object: String?
    var group: String?
    var material: String?
    var faces = ObjFaces()
}

private struct ObjChunk {
    var places: [SIMD3<Double>] = []
    var colors: [SIMD4<Float>] = []
    var coordinates: [SIMD2<Float>] = []
    var normals: [SIMD3<Float>] = []
    var runs = [ObjRun()]
    var libraries: [String] = []
    var curves = 0
}

private struct ObjName: Hashable {
    let object: String
    let group: String
}

private struct ObjBody {
    var slots: OrderedDictionary<String, UInt32> = [:]
    var worn: [UInt32] = []
    var faces = ObjFaces()

    mutating func take(_ run: ObjFaces, wearing material: String) {
        let slot = slots[material] ?? UInt32(slots.count)
        slots[material] = run.counts.isEmpty ? slots[material] : slot
        worn += repeatElement(slot, count: run.counts.count)
        faces.append(run)
    }
}

// --- [READING] -------------------------------------------------------------------------

extension ObjChunk {
    fileprivate mutating func take(_ line: inout TextLine, after base: ObjCounts, of whole: ObjCounts) {
        func row(_ stated: Int, _ start: Int, _ held: Int) -> Int { stated > 0 ? stated - 1 : stated < 0 ? start + held + stated : -1 }
        func corner(_ stated: SIMD3<Int>) -> (place: UInt32, coordinate: Int32, normal: Int32) {
            let (coordinate, normal) = (row(stated.y, base.coordinates, coordinates.count), row(stated.z, base.normals, normals.count))
            return (
                UInt32(exactly: row(stated.x, base.places, places.count)) ?? .max, Int32(clamping: coordinate < 0 ? whole.coordinates : coordinate),
                Int32(clamping: normal < 0 ? whole.normals : normal)
            )
        }
        switch line.key() {
        case "v"?:
            places.append(line.place())
            switch whole.colored == whole.places {
            case true: colors.append(SIMD4(SIMD3<Float>(line.place()).decodedSRGB, 1))
            case false: ()
            }
        case "vt"?: coordinates.append(SIMD2(Float(line.number() ?? 0), Float(line.number() ?? 0)))
        case "vn"?: normals.append(SIMD3<Float>(line.place()))
        case "f"?:
            let run = runs.count - 1
            let start = runs[run].faces.corners.count
            sequence(state: line) { line in line.numbers() }.map(corner).forEach { held in
                runs[run].faces.corners.append(held.place)
                switch whole.coordinates > 0 {
                case true: runs[run].faces.coordinates.append(held.coordinate)
                case false: ()
                }
                switch whole.normals > 0 {
                case true: runs[run].faces.normals.append(held.normal)
                case false: ()
                }
            }
            runs[run].faces.counts.append(Int32(clamping: runs[run].faces.corners.count - start))
        case "l"?:
            let ends = sequence(state: line) { line in line.numbers() }.map { stated in corner(stated).place }
            runs[runs.count - 1].faces.lines += ends.adjacentPairs().map { one, other in SIMD2(one, other) }
        case "o"?: runs.append(ObjRun(object: line.rest(), group: ""))
        case "g"?: runs.append(ObjRun(group: line.rest()))
        case "usemtl"?: runs.append(ObjRun(material: line.rest().split(whereSeparator: \.isWhitespace).joined(separator: " ")))
        case "mtllib"?: libraries.append(line.rest())
        case "curv"?, "curv2"?, "surf"?: curves += 1
        case .some, nil: ()
        }
    }
}

extension ModelFile {
    func obj() async throws(RenderingError) -> ModelImport {
        let lines = TextLines(try contents())
        let counted = try await lines.chunks.concurrentMap { chunk async throws(RenderingError) in
            try RenderingError.checkCancellation()
            return lines.read(chunk, into: ObjCounts()) { counts, line in
                switch line.key() {
                case "v"?:
                    _ = line.place()
                    counts.places += 1
                    counts.colored += line.place().sum().isFinite ? 1 : 0
                case "vt"?: counts.coordinates += 1
                case "vn"?: counts.normals += 1
                case .some, nil: ()
                }
            }
        }
        await progress?(0.15)
        let bases = Array(counted.reductions(ObjCounts(), +))
        let whole = bases[counted.count]
        try RenderingError.require(whole.places < Int(Int32.max) && whole.coordinates < Int(Int32.max) && whole.normals < Int(Int32.max), .capacity(whole.places, limit: Int(Int32.max)))
        let read = try await Array(zip(lines.chunks, bases)).concurrentMap { chunk, base async throws(RenderingError) in
            try RenderingError.checkCancellation()
            return lines.read(chunk, into: ObjChunk()) { held, line in held.take(&line, after: base, of: whole) }
        }
        await progress?(0.4)
        return try await built(from: read, of: whole)
    }

    private func built(from read: [ObjChunk], of whole: ObjCounts) async throws(RenderingError) -> ModelImport {
        var assembly = try ModelAssembly(self, up: assumed.up ?? SIMD3(0, 1, 0), meters: nil)
        let (places, colors) = (read.flatMap(\.places), read.flatMap(\.colors))
        let (coordinates, normals) = (read.flatMap(\.coordinates) + [.zero], read.flatMap(\.normals) + [.zero])
        let bodies = Self.bodies(of: read.flatMap(\.runs)).filter { _, body in !body.faces.counts.isEmpty || !body.faces.lines.isEmpty }
        let names = Array(bodies.keys)
        let meshes = try await meshes(names, in: &assembly, from: 0.4) { name throws(RenderingError) in
            let faces = bodies[name]?.faces ?? ObjFaces()
            let used = faces.corners + faces.lines.flatMap { line in [line.x, line.y] }
            let (least, most) = (Int(used.min() ?? 0), Int(used.max() ?? 0))
            let shown = shown(name)
            switch most < places.count {
            case false: throw refusal(at: shown, "names a vertex beyond its \(places.count) in \(shown)")
            case true: ()
            }
            let (kept, rows) = Self.kept(used, within: least...most)
            func column<Value: BitwiseCopyable & Sendable>(_ values: [Value], _ rows: [Int32]) -> PolygonMesh.Column<Value>? {
                rows.isEmpty ? nil : PolygonMesh.Column(values: values, rows: rows, rate: .corner)
            }
            return PolygonMesh(
                name: shown, positions: .double(kept.map { place in places[place] }), counts: faces.counts, corners: Array(rows.prefix(faces.corners.count)), normals: column(normals, faces.normals),
                coordinates: column(coordinates, faces.coordinates), colors: colors.isEmpty ? nil : PolygonMesh.Column(values: kept.map { place in colors[place] }, rate: .vertex),
                slots: bodies[name]?.worn ?? [], lines: rows.dropFirst(faces.corners.count).chunks(ofCount: 2).map { ends in SIMD2(ends[ends.startIndex], ends[ends.startIndex + 1]) })
        }
        let objects = Set(names.filter { name in !name.object.isEmpty && !name.group.isEmpty && name.object != name.group }.map(\.object)).sorted()
        let groups = Dictionary(uniqueKeysWithValues: objects.map { object in (object, assembly.group(object, in: assembly.root)) })
        bodies.compactMap { name, body in meshes[name].map { mesh in (name: name, looks: body.slots.keys, mesh: mesh) } }.forEach { name, materials, mesh in
            let looks = materials.map { material in material.isEmpty ? ModelAssembly.Look.plain : .material(material) }
            assembly.place(mesh, named: self.shown(name), in: groups[name.object] ?? assembly.root, wearing: looks)
        }
        let curves = read.reduce(0) { sum, chunk in sum + chunk.curves }
        assembly.losses += curves > 0 ? [.shape(name, kind: "free-form curve or surface")] : []
        let opened = Array(read.flatMap(\.libraries).uniqued()).map { library in (library: library, graphs: graphs(in: library)) }
        assembly.losses += opened.filter { _, graphs in graphs == nil }.map { library, _ in .file(library) }
        return try await assembly.finished(opened.flatMap { _, graphs in graphs ?? [] }, in: PictureFolder(of: url))
    }

    private static func bodies(of runs: [ObjRun]) -> OrderedDictionary<ObjName, ObjBody> {
        var (object, group, material) = ("", "", "")
        return runs.reduce(into: [:]) { bodies, run in
            (object, group, material) = (run.object ?? object, run.group ?? group, run.material ?? material)
            bodies[ObjName(object: object, group: group), default: ObjBody()].take(run.faces, wearing: material)
        }
    }

    private static func kept(_ used: [UInt32], within range: ClosedRange<Int>) -> (places: [Int], rows: [UInt32]) {
        switch range.count <= 4 * used.count {
        case true: return (Array(range), used.map { place in place - UInt32(range.lowerBound) })
        case false:
            let places = OrderedSet(used)
            return (places.map { place in Int(place) }, used.map { place in UInt32(places.firstIndex(of: place) ?? 0) })
        }
    }

    private func shown(_ name: ObjName) -> String { [name.group, name.object, title].first { name in !name.isEmpty } ?? title }

    private func graphs(in library: String) -> [SurfaceGraph]? {
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let texts = ([library] + library.split(separator: " ").map { name in String(name) }).lazy.compactMap { name -> Data? in
            let file = folder.appending(path: name.replacing("\\", with: "/")).standardizedFileURL
            return file.path(percentEncoded: false).hasPrefix(folder.path(percentEncoded: false)) ? try? Data(contentsOf: file, options: .mappedIfSafe) : nil
        }
        return texts.first.map { text in SurfaceGraph.surfaces(ofMTL: String(decoding: text, as: UTF8.self)) }
    }
}
