internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import Rendering
internal import System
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

    private struct Plane {
        let name: String
        let layer: Int
        let lane: Int
    }

    public var width: Int
    public var height: Int
    public var layers: [Layer]
    public var attributes: OrderedDictionary<String, String> = [:]
    public var compression: Compression = .block

    private var planes: [Plane] {
        layers.enumerated().flatMap { index, layer in
            layer.channels.enumerated().map { lane, channel in Plane(name: layer.name.isEmpty ? channel : "\(layer.name).\(channel)", layer: index, lane: lane) }
        }.sorted { one, other in one.name.utf8.lexicographicallyPrecedes(other.name.utf8) }
    }
}

extension OpenEXR {
    public func write(to url: URL, linesAtOnce: Int = 256, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]) async throws(RenderingError) {
        try await [url].withSecurityScope { () async throws(RenderingError) in
            try await writeFile(at: url) { file async throws(RenderingError) in try await store(at: file, linesAtOnce: linesAtOnce, values) }
        }
    }

    func store(at url: URL, linesAtOnce: Int = 256, _ values: (Range<Int>) async throws(RenderingError) -> [[SIMD4<Float>]]) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let (planes, lines, sides) = (planes, compression.lines, 1...Int(Int32.max))
        try RenderingError.require(
            linesAtOnce > 0 && sides.contains(width) && sides.contains(height) && !planes.isEmpty && layers.allSatisfy { layer in layer.channels.count <= SIMD4<Float>.scalarCount }, .parameters)
        try RenderingError.require(planes.count <= sides.upperBound / (width * lines * MemoryLayout<Float>.size), .parameters)
        let header = try header(of: planes)
        let entry = MemoryLayout<Int64>.size
        let owner = try OwnedFileDescriptor(writing: header, to: url)
        let file = owner.descriptor
        var end = Int64(header.count + (height + lines - 1) / lines * entry)
        let step = max(1, min(linesAtOnce, height) / lines) * lines
        let groupSize = ProcessInfo.processInfo.activeProcessorCount * lines
        try await (0..<height).chunks(ofCount: step).async.forEach { rows async throws(RenderingError) in
            try RenderingError.checkCancellation()
            let held = try await values(rows)
            try RenderingError.checkCancellation()
            try RenderingError.require(held.count == layers.count && held.allSatisfy { layer in layer.count == rows.count * width }, .parameters)
            try await rows.chunks(ofCount: groupSize).async.forEach { group async throws(RenderingError) in
                let blocks = try await group.chunks(ofCount: lines).concurrentMap { range throws(RenderingError) in try block(range, of: planes, in: held, from: rows.lowerBound) }
                var offsets = Data(capacity: blocks.count * entry)
                try blocks.forEach { block throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    withUnsafeBytes(of: end.littleEndian) { bytes in unsafe offsets.append(contentsOf: bytes) }
                    let written = try RenderingError.bridging(as: RenderingError.unwritten) { try file.writeAll(toAbsoluteOffset: end, block) }
                    end += Int64(written)
                }
                _ = try RenderingError.bridging(as: RenderingError.unwritten) { try file.writeAll(toAbsoluteOffset: Int64(header.count + group.lowerBound / lines * entry), offsets) }
            }
        }
        try RenderingError.checkCancellation()
        do throws(Errno) { try owner.close() } catch { throw .unwritten(error as NSError) }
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
        var samples: [UInt32] = []
        samples.reserveCapacity(lines.count * planes.count * width)
        try lines.forEach { line throws(RenderingError) in
            try RenderingError.checkCancellation()
            let row = ((line - origin) * width)..<((line - origin + 1) * width)
            planes.forEach { plane in samples.append(contentsOf: values[plane.layer][row].lazy.map { texel in texel[plane.lane].bitPattern.littleEndian }) }
        }
        let packed = try compression == .uncompressed ? nil : samples.packed()
        let length = packed?.count ?? samples.span.bytes.byteCount
        var result = Data(capacity: 2 * MemoryLayout<Int32>.size + length)
        result.append(Int32(lines.lowerBound).stored)
        result.append(Int32(length).stored)
        switch packed {
        case .some(let bytes): result.append(contentsOf: bytes)
        case nil: samples.withUnsafeBytes { bytes in unsafe result.append(contentsOf: bytes) }
        }
        return result
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OwnedFileDescriptor {
    init(writing header: Data, to url: URL) throws(RenderingError) {
        self = try RenderingError.bridging(as: RenderingError.unwritten) {
            let file = try FileDescriptor.open(url.localPath, .writeOnly, options: [.create, .truncate, .closeOnExec], permissions: [.ownerReadWrite, .groupReadWrite, .otherReadWrite])
            let owner = Self(file)
            _ = try file.writeAll(header)
            return owner
        }
    }
}

extension [UInt32] {
    fileprivate func packed() throws(RenderingError) -> ArraySlice<UInt8>? {
        let bytes = span.bytes
        let half = bytes.byteCount / 2
        var changes = [UInt8](repeating: 0, count: bytes.byteCount)
        changes[0] = bytes[0]
        changes[half] = bytes[1] &- bytes[bytes.byteCount - 2] &+ 128
        (1..<half).forEach { index in
            let even = 2 * index
            changes[index] = bytes[even] &- bytes[even - 2] &+ 128
            changes[half + index] = bytes[even + 1] &- bytes[even - 1] &+ 128
        }
        try RenderingError.checkCancellation()
        var length = compressBound(uLong(changes.count))
        var packed = [UInt8](repeating: 0, count: Int(length))
        let status = unsafe compress2(&packed, &length, changes, uLong(changes.count), 4)
        try RenderingError.require(status == Z_OK, .unwritten(nil))
        return Int(length) < changes.count ? packed.prefix(Int(length)) : nil
    }
}

extension FixedWidthInteger { fileprivate var stored: Data { withUnsafeBytes(of: littleEndian) { bytes in unsafe Data(bytes) } } }

extension String { fileprivate var terminated: Data { Data(utf8) + [0] } }
