internal import Concurrency
internal import Foundation
internal import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelFile {
    private static let head = 84
    private static let facet = 50
    private static let slice = 1 << 16

    func stl() async throws(RenderingError) -> ModelImport {
        let data = try contents()
        let count = data.count < Self.head ? 0 : unsafe data.withUnsafeBytes { bytes in Int(unsafe UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 80, as: UInt32.self))) }
        let isBinary = data.count - Self.head >= count * Self.facet && (count > 0 || !data.starts(with: Array("solid".utf8)))
        let assembly = try ModelAssembly(self, up: assumed.up ?? SIMD3(0, 0, 1), meters: nil)
        return try await (isBinary ? facets(of: data, count: count, in: assembly) : solids(of: data, in: assembly)).finished()
    }

    private func facets(of data: Data, count: Int, in assembly: ModelAssembly) async throws(RenderingError) -> ModelAssembly {
        try RenderingError.require(count > 0 && count <= Int(UInt32.max) / 3, .capacity(count, limit: Int(UInt32.max) / 3))
        let storage = try MeshStorage([.positions: 3 * count, .triangles: 3 * count], on: device)
        try await slices(of: count) { triangles in
            let corners = (3 * triangles.lowerBound)..<(3 * triangles.upperBound)
            let places = unsafe data.withUnsafeBytes { bytes in
                corners.map { corner in
                    let start = Self.head + corner / 3 * Self.facet + (corner % 3 + 1) * MemoryLayout<packed_float3>.size
                    func lane(_ lane: Int) -> Float { unsafe Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: start + 4 * lane, as: UInt32.self))) }
                    return packed_float3(x: lane(0), y: lane(1), z: lane(2))
                }
            }
            storage.write(places, to: .positions, at: corners.lowerBound)
            storage.write(UInt32(corners.lowerBound)..<UInt32(corners.upperBound), to: .triangles, at: corners.lowerBound)
        }
        let mesh = try named(title) { () throws(RenderingError) in try SurfaceMesh(storage, isOutlined: count < assumed.mostOutlined) }
        var assembly = assembly
        assembly.place(mesh, named: title, in: assembly.root, wearing: [.plain])
        return assembly
    }

    private func solids(of data: Data, in assembly: ModelAssembly) async throws(RenderingError) -> ModelAssembly {
        let solids = try await TextLines(data).solids()
        var assembly = assembly
        let meshes = try await meshes(Array(solids.indices), in: &assembly) { solid in
            PolygonMesh(name: solids[solid].name, positions: .single(solids[solid].places), corners: Array(0..<UInt32(solids[solid].places.count)))
        }
        meshes.sorted { one, other in one.key < other.key }.forEach { solid, mesh in assembly.place(mesh, named: solids[solid].name, in: assembly.root, wearing: [.plain]) }
        return assembly
    }

    func named<Value>(_ name: String, _ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        do throws(RenderingError) { return try body() } catch .unmet(.parameters) { throw refusal(at: name, "holds a place that is no number, or a triangle that names a place beyond its own") }
    }

    func slices(of count: Int, over shares: ClosedRange<Double> = 0...ModelFile.share, _ work: @escaping @Sendable (Range<Int>) throws(RenderingError) -> Void) async throws(RenderingError) {
        let done = Mutex(0)
        _ = try await stride(from: 0, to: count, by: Self.slice).map { first in first..<min(count, first + Self.slice) }.concurrentMap { [progress] rows async throws(RenderingError) in
            try RenderingError.checkCancellation()
            try work(rows)
            let share = done.withLock { done in
                done += rows.count
                return Double(done) / Double(count)
            }
            await progress?(shares.lowerBound + (shares.upperBound - shares.lowerBound) * share)
        }
    }
}

extension TextLines {
    fileprivate func solids() async throws(RenderingError) -> [(name: String, places: [SIMD3<Float>])] {
        let parts = try await chunks.concurrentMap { chunk async throws(RenderingError) in
            try RenderingError.checkCancellation()
            return read(chunk, into: [(name: String?, places: [SIMD3<Float>])]()) { solids, line in
                switch line.key() {
                case "solid"?: solids.append((line.rest(), []))
                case "vertex"?:
                    solids += solids.isEmpty ? [(nil, [])] : []
                    solids[solids.count - 1].places.append(SIMD3<Float>(line.place()))
                case .some, nil: ()
                }
            }
        }
        return parts.joined().reduce(into: [(name: String, places: [SIMD3<Float>])]()) { solids, part in
            switch (part.name, solids.isEmpty) {
            case (let name?, _): solids.append((name.isEmpty ? "solid \(solids.count + 1)" : name, part.places))
            case (nil, true): solids.append(("solid", part.places))
            case (nil, false): solids[solids.count - 1].places += part.places
            }
        }
    }
}
