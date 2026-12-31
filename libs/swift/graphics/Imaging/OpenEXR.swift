internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import Rendering
internal import zlib

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OpenEXR: Sendable {
    @MemberwiseInit(.public) public struct Layer: Equatable, Sendable {
        @Init(label: "_") public var name: String
        public var channels: [String]
    }

    public enum Compression: UInt8, Sendable {
        case uncompressed = 0
        case line = 2
        case block = 3

        fileprivate var lines: Int {
            switch self {
            case .uncompressed, .line: 1
            case .block: 16
            }
        }
    }

    fileprivate struct Plane {
        let name: String
        let layer: Int
        let lane: Int

        static func name(of channel: String, in layer: String) -> String { layer.isEmpty ? channel : "\(layer).\(channel)" }
    }

    public var width: Int
    public var height: Int
    public var layers: [Layer]
    public var attributes: OrderedDictionary<String, String> = [:]
    public var compression: Compression = .block

    fileprivate var planes: [Plane] {
        layers.enumerated().flatMap { index, layer in layer.channels.enumerated().map { lane, channel in Plane(name: Plane.name(of: channel, in: layer.name), layer: index, lane: lane) } }.sorted {
            one, other in one.name.utf8.lexicographicallyPrecedes(other.name.utf8)
        }
    }
}

extension OpenEXR {
    public func write(to url: URL, linesAtOnce: Int = 256, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]) async throws(RenderingError) {
        try await writeFile(at: url) { file async throws(RenderingError) in try await store(at: file, linesAtOnce: linesAtOnce, values) }
    }

    func store(at url: URL, linesAtOnce: Int = 256, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]) async throws(RenderingError) {
        let (planes, lines, sides) = (planes, compression.lines, 1...Int(Int32.max))
        try RenderingError.require(
            linesAtOnce > 0 && sides.contains(width) && sides.contains(height) && !planes.isEmpty && layers.allSatisfy { layer in layer.channels.count <= SIMD4<Float>.scalarCount }, .parameters)
        try RenderingError.require(planes.count <= sides.upperBound / (width * lines * MemoryLayout<Float>.size), .parameters)
        let header = try header(of: planes)
        let table = (height + lines - 1) / lines * MemoryLayout<UInt64>.size
        let file = try RenderingError.bridging(as: RenderingError.unwritten) {
            try (header + Data(count: table)).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            _ = try file.seekToEnd()
            return file
        }
        defer { try? file.close() }
        var (offsets, end) = (Data(capacity: table), UInt64(header.count + table))
        let step = max(1, min(linesAtOnce, height) / lines) * lines
        try await stride(from: 0, to: height, by: step).async.forEach { start async throws(RenderingError) in
            let rows = start..<min(height, start + step)
            let held = try await values(rows)
            try RenderingError.require(held.count == layers.count && held.allSatisfy { layer in layer.count == rows.count * width }, .parameters)
            let blocks = try await Array(stride(from: rows.lowerBound, to: rows.upperBound, by: lines)).concurrentMap { first throws(RenderingError) in
                try block(first..<min(rows.upperBound, first + lines), of: planes, in: held, from: rows.lowerBound)
            }
            blocks.forEach { block in
                offsets.append(end.stored)
                end += UInt64(block.count)
            }
            try RenderingError.bridging(as: RenderingError.unwritten) { try blocks.forEach { block in try file.write(contentsOf: block) } }
        }
        try RenderingError.bridging(as: RenderingError.unwritten) {
            try file.seek(toOffset: UInt64(header.count))
            try file.write(contentsOf: offsets)
            try file.close()
        }
    }

    private func header(of planes: [Plane]) throws(RenderingError) -> Data {
        func words(_ numbers: [Int32]) -> Data { Data(numbers.map(\.stored).joined()) }
        let kind = words([2, 0, 1, 1])
        let channels = Data(planes.map { plane in plane.name.terminated + kind }.joined())
        let window = words([0, 0, Int32(width) - 1, Int32(height) - 1])
        let stated: [(name: String, type: String, value: Data)] = [
            ("channels", "chlist", channels + [0]), ("compression", "compression", Data([compression.rawValue])), ("dataWindow", "box2i", window), ("displayWindow", "box2i", window),
            ("lineOrder", "lineOrder", Data([0])), ("pixelAspectRatio", "float", Float(1).bitPattern.stored), ("screenWindowCenter", "v2f", Data(count: 8)),
            ("screenWindowWidth", "float", Float(1).bitPattern.stored)
        ]
        let rows = stated + attributes.map { name, text in (name: name, type: "string", value: Data(text.utf8)) }
        let lists = [rows.map(\.name), planes.map(\.name)]
        let isStated = lists.allSatisfy { names in Set(names).count == names.count && names.allSatisfy { name in (1...255).contains(name.utf8.count) && !name.utf8.contains(0) } }
        try RenderingError.require(isStated && rows.allSatisfy { row in Int32(exactly: row.value.count) != nil }, .parameters)
        let hasLongNames = lists.joined().contains { name in name.utf8.count > 31 }
        let parts = rows.flatMap { row -> [Data] in [row.name.terminated, row.type.terminated, Int32(row.value.count).stored, row.value] }
        return Data(([words([20_000_630, hasLongNames ? 0x402 : 2])] + parts + [Data([0])]).joined())
    }

    private func block(_ lines: Range<Int>, of planes: [Plane], in values: [[SIMD4<Float>]], from origin: Int) throws(RenderingError) -> Data {
        var samples: [Float] = []
        samples.reserveCapacity(lines.count * planes.count * width)
        lines.forEach { line in
            let row = ((line - origin) * width)..<((line - origin + 1) * width)
            planes.forEach { plane in samples.append(contentsOf: values[plane.layer][row].lazy.map { texel in texel[plane.lane] }) }
        }
        let packed = try compression == .uncompressed ? nil : samples.packed()
        let kept = packed ?? samples.withUnsafeBytes { bytes in unsafe Data(bytes) }
        return Int32(lines.lowerBound).stored + Int32(kept.count).stored + kept
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [Float] {
    fileprivate func packed() throws(RenderingError) -> Data? {
        let half = count * MemoryLayout<Float>.size / 2
        var changes = [UInt8](repeating: 0, count: 2 * half)
        indices.forEach { index in
            let (bits, place) = (self[index].bitPattern, 2 * index)
            changes[place] = UInt8(truncatingIfNeeded: bits)
            changes[place + 1] = UInt8(truncatingIfNeeded: bits >> 16)
            changes[half + place] = UInt8(truncatingIfNeeded: bits >> 8)
            changes[half + place + 1] = UInt8(truncatingIfNeeded: bits >> 24)
        }
        (1..<changes.count).reversed().forEach { index in changes[index] = changes[index] &- changes[index - 1] &+ 128 }
        var length = compressBound(uLong(changes.count))
        var packed = [UInt8](repeating: 0, count: Int(length))
        let status = unsafe compress2(&packed, &length, changes, uLong(changes.count), 4)
        try RenderingError.require(status == Z_OK, .unwritten(nil))
        return Int(length) < changes.count ? Data(packed.prefix(Int(length))) : nil
    }
}

extension FixedWidthInteger { fileprivate var stored: Data { withUnsafeBytes(of: littleEndian) { bytes in unsafe Data(bytes) } } }

extension String { fileprivate var terminated: Data { Data(utf8) + [0] } }
