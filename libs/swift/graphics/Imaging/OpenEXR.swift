internal import AsyncAlgorithms
internal import Concurrency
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
        case none = 0
        case line = 2
        case block = 3

        fileprivate var lines: Int {
            switch self {
            case .none, .line: 1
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
        layers.enumerated().flatMap { index, layer in
            layer.channels.enumerated().map { lane, channel in Plane(name: Plane.name(of: channel, in: layer.name), layer: index, lane: lane) }
        }.sorted { one, other in one.name.utf8.lexicographicallyPrecedes(other.name.utf8) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OpenEXR {
    public func write(
        to url: URL, linesAtOnce: Int = 256, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]
    ) async throws(RenderingError) {
        let planes = planes
        let isStated = width > 0 && height > 0 && !planes.isEmpty && layers.allSatisfy { layer in layer.channels.count <= SIMD4<Float>.scalarCount }
        try RenderingError.require(isStated && Set(planes.map(\.name)).count == planes.count, .parameters)
        _ = try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await store(at: staging.appending(component: url.lastPathComponent), planes, linesAtOnce: linesAtOnce, values)
            return [url.lastPathComponent]
        }
    }

    private func store(
        at url: URL, _ planes: [Plane], linesAtOnce: Int, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]
    ) async throws(RenderingError) {
        let (lines, header) = (compression.lines, header(of: planes))
        let table = (height + lines - 1) / lines * MemoryLayout<UInt64>.size
        let file = try RenderingError.bridging(as: RenderingError.unwritten) {
            try (header + Data(count: table)).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            _ = try file.seekToEnd()
            return file
        }
        defer { _ = Result { try file.close() } }
        var (offsets, end) = (Data(), UInt64(header.count + table))
        let step = max(1, linesAtOnce / lines) * lines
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
        }
    }

    // --- [BLOCKS]

    private func block(_ lines: Range<Int>, of planes: [Plane], in values: [[SIMD4<Float>]], from origin: Int) throws(RenderingError) -> Data {
        var samples = [Float](repeating: 0, count: lines.count * planes.count * width)
        lines.enumerated().forEach { row, line in
            planes.enumerated().forEach { place, plane in
                let (texels, source, target) = (values[plane.layer], (line - origin) * width, (row * planes.count + place) * width)
                (0..<width).forEach { column in samples[target + column] = texels[source + column][plane.lane] }
            }
        }
        let bytes = samples.withUnsafeBytes { bytes in unsafe Array(bytes) }
        let packed = try compression == .none ? bytes : bytes.packed()
        let kept = packed.count < bytes.count ? packed : bytes
        return Int32(lines.lowerBound).stored + Int32(kept.count).stored + kept
    }

    // --- [HEADER]

    private func header(of planes: [Plane]) -> Data {
        func words(_ numbers: [Int32]) -> Data { Data(joining: numbers.map(\.stored)) }
        let kind = words([2, 0, 1, 1])
        let channels = Data(joining: planes.map { plane in plane.name.terminated + kind })
        let window = words([0, 0, Int32(width) - 1, Int32(height) - 1])
        let stated: [(name: String, type: String, value: Data)] = [
            ("channels", "chlist", channels + [0]), ("compression", "compression", Data([compression.rawValue])), ("dataWindow", "box2i", window), ("displayWindow", "box2i", window),
            ("lineOrder", "lineOrder", Data([0])), ("pixelAspectRatio", "float", Float(1).bitPattern.stored), ("screenWindowCenter", "v2f", Data(count: 8)),
            ("screenWindowWidth", "float", Float(1).bitPattern.stored)
        ]
        let rows = stated + attributes.map { name, text in (name: name, type: "string", value: Data(text.utf8)) }
        let hasLongNames = (rows.map(\.name) + planes.map(\.name)).contains { name in name.utf8.count > 31 }
        let parts = rows.flatMap { row -> [Data] in [row.name.terminated, row.type.terminated, Int32(row.value.count).stored, row.value] }
        return Data(joining: [words([20_000_630, hasLongNames ? 0x402 : 2])] + parts + [Data([0])])
    }
}

extension [UInt8] {
    fileprivate func packed() throws(RenderingError) -> Self {
        let half = (count + 1) / 2
        func parted(_ index: Int) -> UInt8 { index < half ? self[2 * index] : self[2 * (index - half) + 1] }
        let changes = indices.map { index in index == 0 ? parted(0) : parted(index) &- parted(index - 1) &+ 128 }
        var length = compressBound(uLong(count))
        var packed = Self(repeating: 0, count: Int(length))
        let status = unsafe compress2(&packed, &length, changes, uLong(count), 4)
        try RenderingError.require(status == Z_OK, .parameters)
        return Array(packed.prefix(Int(length)))
    }
}

extension FixedWidthInteger { fileprivate var stored: Data { withUnsafeBytes(of: littleEndian) { bytes in unsafe Data(bytes) } } }

extension String { fileprivate var terminated: Data { Data(utf8) + [0] } }

extension Data { init(joining parts: [Data]) { self = parts.reduce(into: Data()) { held, part in held.append(part) } } }
