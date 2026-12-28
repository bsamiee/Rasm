internal import Algorithms
internal import CryptoKit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct PolygonMesh: Sendable {
    enum Rate: Sendable {
        case whole
        case face
        case vertex
        case corner
    }

    struct Column<Value: BitwiseCopyable & Sendable>: Sendable {
        let values: [Value]
        var rows: [Int32]? = nil
        let rate: Rate
    }

    private static let mostCorners = 1 << 14

    let name: String
    var positions: MeshPositions
    var counts: [Int32] = []
    var corners: [UInt32] = []
    var normals: Column<SIMD3<Float>>? = nil
    var coordinates: Column<SIMD2<Float>>? = nil
    var colors: Column<SIMD4<Float>>? = nil
    var slots: [UInt32] = []
    var holes: Set<Int32> = []
    var lines: [SIMD2<UInt32>] = []
    var isClockwise = false

    var size: Int { positions.count + corners.count + lines.count }

    private var faceCount: Int { counts.isEmpty ? corners.count / 3 : counts.count }

    // --- [CHECKS]

    private func refusal(_ reason: String) -> RenderingError { .refused(RenderingError.Refusal(.malformed, at: name, stating: "\(name) \(reason)")) }

    func fitted() throws(RenderingError) -> (mesh: Self, lost: [String]) {
        let stated = counts.reduce(0) { sum, count in sum + max(Int(count), 0) }
        switch true {
        case !counts.isEmpty && stated != corners.count: throw refusal("states faces of \(stated) corners and holds \(corners.count)")
        case counts.isEmpty && !corners.count.isMultiple(of: 3): throw refusal("holds \(corners.count) corners, which make no whole triangles")
        case !corners.allSatisfy({ corner in corner < positions.count }) || !lines.allSatisfy({ line in line.max() < positions.count }): throw refusal("names a place beyond its \(positions.count)")
        case !positions.areFinite: throw refusal("holds a place that is no number")
        case _:
            var mesh = self
            let lost = [mesh.settle(\.normals) ? "normals" : nil, mesh.settle(\.coordinates) ? "texture coordinates" : nil, mesh.settle(\.colors) ? "colors" : nil]
            mesh.slots = slots.count == faceCount ? slots : []
            return (mesh, lost.compactMap(\.self))
        }
    }

    private mutating func settle<Value: BitwiseCopyable & Sendable>(_ member: WritableKeyPath<Self, Column<Value>?>) -> Bool {
        let isLost = self[keyPath: member].map { column in !holds(column) } ?? false
        self[keyPath: member] = isLost ? nil : self[keyPath: member]
        return isLost
    }

    private func holds(_ column: Column<some BitwiseCopyable & Sendable>) -> Bool {
        let wanted =
            switch column.rate {
            case .whole: 1
            case .face: faceCount
            case .vertex: positions.count
            case .corner: corners.count
            }
        return (column.rows?.count ?? column.values.count) == wanted && column.rows?.allSatisfy { row in column.values.indices.contains(Int(row)) } ?? true
    }

    // --- [IDENTITY]

    var digest: SHA256.Digest {
        var hash = SHA256()
        func take(_ column: [some BitwiseCopyable]?) {
            withUnsafeBytes(of: column?.count ?? -1) { bytes in unsafe hash.update(bufferPointer: bytes) }
            column?.withUnsafeBytes { bytes in unsafe hash.update(bufferPointer: bytes) }
        }
        switch positions {
        case .single(let places): take(places.map { place in SIMD4(place, 0) })
        case .double(let places): take(places.map { place in SIMD4(place, 0) })
        }
        take(normals?.values.map { normal in SIMD4(normal, 0) })
        take(coordinates?.values)
        take(colors?.values)
        [normals?.rows, coordinates?.rows, colors?.rows, counts].forEach { rows in take(rows) }
        take(corners)
        take(slots)
        take(holes.sorted())
        take(lines)
        take([isClockwise])
        return hash.finalize()
    }

    // --- [TRIANGLES]

    func surface(isOutlined: Bool, on device: any MTLDevice) async throws(RenderingError) -> SurfaceMesh {
        let cut = triangles
        return try await SurfaceMesh(
            positions: positions, triangles: cut.corners.map { corner in corners[Int(corner)] }, normals: laid(normals, over: cut), coordinates: laid(coordinates, over: cut),
            colors: laid(colors, over: cut), slots: slots.isEmpty ? [] : cut.faces.map { face in slots[Int(face)] }, lines: lines, isOutlined: isOutlined, on: device)
    }

    private func laid<Value: BitwiseCopyable & Sendable>(_ column: Column<Value>?, over cut: (corners: [UInt32], faces: [UInt32])) -> MeshAttribute<Value>? {
        column.map { column in
            func value(at place: Int) -> Value { column.values[column.rows.map { rows in Int(rows[place]) } ?? place] }
            return switch column.rate {
            case .whole: .vertices([Value](repeating: value(at: 0), count: positions.count))
            case .face: .corners(cut.faces.flatMap { face in repeatElement(value(at: Int(face)), count: 3) })
            case .vertex: .vertices(column.rows == nil ? column.values : (0..<positions.count).map(value))
            case .corner: .corners(cut.corners.map { corner in value(at: Int(corner)) })
            }
        }
    }

    private var triangles: (corners: [UInt32], faces: [UInt32]) {
        let room = max(0, corners.count - 2 * faceCount)
        var (cut, faces, first): ([UInt32], [UInt32], Int) = ([], [], 0)
        cut.reserveCapacity(3 * room)
        faces.reserveCapacity(room)
        func add(_ one: Int, _ other: Int, _ last: Int, of face: Int) {
            cut.append(UInt32(one))
            cut.append(UInt32(isClockwise ? last : other))
            cut.append(UInt32(isClockwise ? other : last))
            faces.append(UInt32(face))
        }
        (0..<faceCount).forEach { face in
            let (start, count) = (first, counts.isEmpty ? 3 : max(Int(counts[face]), 0))
            first += count
            switch holes.contains(Int32(face)) ? 0 : count {
            case ..<3: ()
            case 3: add(start, start + 1, start + 2, of: face)
            case _: ears(from: start, count: count).forEach { ear in add(start + ear.x, start + ear.y, start + ear.z, of: face) }
            }
        }
        return (cut, faces)
    }

    private func ears(from start: Int, count: Int) -> [SIMD3<Int>] {
        let places = (0..<count).map { corner in positions[Int(corners[start + corner])] }
        let normal = (1..<(count - 1)).reduce(SIMD3<Double>.zero) { sum, corner in sum + simd_cross(places[corner] - places[0], places[corner + 1] - places[0]) }
        let size = simd_abs(normal)
        let axis = size.x > max(size.y, size.z) ? 0 : size.y > size.z ? 1 : 2
        let (across, up) = normal[axis] < 0 ? ((axis + 2) % 3, (axis + 1) % 3) : ((axis + 1) % 3, (axis + 2) % 3)
        let flat = places.map { place in SIMD2(place[across], place[up]) }
        let ring = PolygonRing(flat)
        let isFanned = ring.isConvex || count > Self.mostCorners
        return isFanned ? (1..<(count - 1)).map { corner in SIMD3(0, corner, corner + 1) } : Array(sequence(state: ring) { ring in ring.ear() })
    }
}

private struct PolygonRing {
    private let flat: [SIMD2<Double>]
    private var before: [Int]
    private var after: [Int]
    private var at = 0
    private var left: Int

    init(_ flat: [SIMD2<Double>]) {
        (self.flat, left) = (flat, flat.count)
        (before, after) = (flat.indices.map { corner in (corner + flat.count - 1) % flat.count }, flat.indices.map { corner in (corner + 1) % flat.count })
    }

    private func turn(_ one: Int, _ other: Int, _ last: Int) -> Double {
        let (way, next) = (flat[other] - flat[one], flat[last] - flat[other])
        return way.x * next.y - way.y * next.x
    }

    var isConvex: Bool { flat.indices.allSatisfy { corner in turn(before[corner], corner, after[corner]) >= 0 } }

    private func isEar(_ tip: Int) -> Bool {
        let (one, last) = (before[tip], after[tip])
        func holds(_ place: Int) -> Bool {
            ![one, tip, last].contains { corner in flat[corner] == flat[place] } && turn(one, tip, place) >= 0 && turn(tip, last, place) >= 0 && turn(last, one, place) >= 0
        }
        return turn(one, tip, last) > 0 && !sequence(first: after[last]) { place in after[place] }.prefix { place in place != one }.contains(where: holds)
    }

    mutating func ear() -> SIMD3<Int>? {
        let tip = sequence(first: at) { [after] corner in after[corner] }.prefix(left).first(where: isEar) ?? at
        let ear = SIMD3(before[tip], tip, after[tip])
        (after[ear.x], before[ear.z], at, left) = (ear.z, ear.x, ear.x, left - 1)
        return left < 2 ? nil : ear
    }
}

// --- [FORMS] ---------------------------------------------------------------------------

extension PolygonMesh {
    struct Band {
        let start: SIMD2<Float>
        let end: SIMD2<Float>
        let startNormal: SIMD2<Float>
        let endNormal: SIMD2<Float>

        init(_ start: SIMD2<Float>, _ end: SIMD2<Float>, facing normals: (SIMD2<Float>, SIMD2<Float>)? = nil) {
            let flat = simd_normalize(SIMD2(end.y - start.y, start.x - end.x))
            (self.start, self.end, startNormal, endNormal) = (start, end, normals?.0 ?? flat, normals?.1 ?? flat)
        }

        static func arc(radius: Float, from first: Float, to last: Float, about height: Float = 0, steps: Int = 12) -> [Self] {
            let ways = (0...steps).map { step in
                let angle = first + (last - first) * Float(step) / Float(steps)
                return SIMD2(max(cos(angle), 0), sin(angle))
            }
            return ways.adjacentPairs().map { one, other in Self(one * radius + SIMD2(0, height), other * radius + SIMD2(0, height), facing: (one, other)) }
        }
    }

    init(turning bands: [Band], about axis: Int, sides: Int = 48, named name: String) {
        func turned(_ place: SIMD2<Float>, _ side: Int) -> SIMD3<Float> {
            let angle = 2 * Float.pi * Float(side % sides) / Float(sides)
            let upright = SIMD3(place.x * cos(angle), place.x * sin(angle), place.y)
            return SIMD3((0..<3).map { lane in upright[(lane + 2 - axis) % 3] })
        }
        let steps = Array(product(bands, 0..<sides))
        let normals = steps.flatMap { band, side in [turned(band.startNormal, side), turned(band.startNormal, side + 1), turned(band.endNormal, side + 1), turned(band.endNormal, side)] }
        self.init(
            name: name, positions: .single(steps.flatMap { band, side in [turned(band.start, side), turned(band.start, side + 1), turned(band.end, side + 1), turned(band.end, side)] }),
            counts: [Int32](repeating: 4, count: steps.count), corners: Array(0..<UInt32(4 * steps.count)), normals: Column(values: normals, rate: .corner))
    }
}
