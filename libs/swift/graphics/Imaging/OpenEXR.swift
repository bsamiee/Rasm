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
        let channels = planes.map { plane in plane.name.terminated + Int32(2).stored + Int32(0).stored + Int32(1).stored + Int32(1).stored }.reduce(Data()) { held, channel in held + channel }
        let window = [0, 0, Int32(width) - 1, Int32(height) - 1].map(\.stored).reduce(Data()) { held, side in held + side }
        let stated: [(name: String, type: String, value: Data)] = [
            ("channels", "chlist", channels + [0]), ("compression", "compression", Data([compression.rawValue])), ("dataWindow", "box2i", window), ("displayWindow", "box2i", window),
            ("lineOrder", "lineOrder", Data([0])), ("pixelAspectRatio", "float", Float(1).bitPattern.stored), ("screenWindowCenter", "v2f", Data(count: 8)),
            ("screenWindowWidth", "float", Float(1).bitPattern.stored)
        ]
        let rows = stated + attributes.map { name, text in (name: name, type: "string", value: Data(text.utf8)) }
        let hasLongNames = (rows.map(\.name) + planes.map(\.name)).contains { name in name.utf8.count > 31 }
        let start = Int32(20_000_630).stored + Int32(hasLongNames ? 0x402 : 2).stored
        return rows.reduce(start) { held, row in held + row.name.terminated + row.type.terminated + Int32(row.value.count).stored + row.value } + [0]
    }
}

extension [UInt8] {
    fileprivate func packed() throws(RenderingError) -> Self {
        let half = (count + 1) / 2
        func parted(_ index: Int) -> UInt8 { index < half ? self[2 * index] : self[2 * (index - half) + 1] }
        let changes = indices.map { index in index == 0 ? parted(0) : parted(index) &- parted(index - 1) &+ 128 }
        var length = unsafe compressBound(uLong(count))
        var packed = Self(repeating: 0, count: Int(length))
        let status = unsafe compress2(&packed, &length, changes, uLong(count), 4)
        try RenderingError.require(status == Z_OK, .parameters)
        return Array(packed.prefix(Int(length)))
    }
}

extension FixedWidthInteger { fileprivate var stored: Data { withUnsafeBytes(of: littleEndian) { bytes in unsafe Data(bytes) } } }

extension String { fileprivate var terminated: Data { Data(utf8) + [0] } }

// --- [READING] -------------------------------------------------------------------------

public struct OpenEXRSource: Sendable {
    private enum Sample: Int32 {
        case whole = 0
        case half = 1
        case float = 2

        var size: Int { self == .half ? 2 : 4 }
    }

    private struct Channel {
        let layer: Int
        let lane: Int
        let sample: Sample
    }

    private struct Part {
        let channels: [Channel]
        let compression: OpenEXR.Compression
        let table: Int
    }

    private struct Attribute {
        let name: String
        let type: String
        let value: Data
    }

    public let file: OpenEXR
    private let data: Data
    private let parts: [Part]
    private let top: Int
    private let isMultipart: Bool

    public init(contentsOf url: URL) throws(RenderingError) {
        let data = try RenderingError.bridging(as: { _ in .unreadable(url) }, { try Data(contentsOf: url, options: .mappedIfSafe) })
        var cursor = Cursor(data: data)
        let (magic, version) = (try cursor.word(), try cursor.word())
        let isMultipart = version & 0x1000 != 0
        try RenderingError.require(magic == 20_000_630 && version & 0xA00 == 0, .parameters)
        var headers = [try Self.header(&cursor)]
        while let next = try isMultipart ? Self.header(&cursor).nonempty : nil { headers.append(next) }
        func stated(_ name: String, in header: [Attribute]) throws(RenderingError) -> Data {
            switch header.first(where: { attribute in attribute.name == name }) {
            case let attribute?: return attribute.value
            case nil: throw .unreadable(url)
            }
        }
        let window = try stated("dataWindow", in: headers[0])
        try RenderingError.require(window.count == 4 * MemoryLayout<Int32>.size, .parameters)
        let sides = (0..<4).map { side in Int(window.number(at: 4 * side, as: Int32.self)) }
        let (width, height) = (sides[2] - sides[0] + 1, sides[3] - sides[1] + 1)
        try RenderingError.require(width > 0 && height > 0, .parameters)

        var layers: OrderedDictionary<String, [String]> = [:]
        let read = try headers.map { header throws(RenderingError) in
            var list = Cursor(data: try stated("channels", in: header))
            var channels: [(layer: String, name: String, sample: Sample)] = []
            let part = header.first { attribute in isMultipart && attribute.name == "name" }.map { attribute in String(decoding: attribute.value, as: UTF8.self) } ?? ""
            while let channel = try Self.channel(&list) { channels.append((channel.layer.isEmpty ? part : channel.layer, channel.name, channel.sample)) }
            channels.forEach { channel in layers[channel.layer, default: []].append(channel.name) }
            let isSame = try stated("dataWindow", in: header) == window
            switch OpenEXR.Compression(rawValue: try stated("compression", in: header).first ?? .max) {
            case let compression? where isSame: return (channels: channels, compression: compression)
            case .some, nil: throw .unreadable(url)
            }
        }
        layers = layers.mapValues { names in names.sorted { one, other in Self.rank(one) < Self.rank(other) } }
        let places = layers.keys
        var table = cursor.place
        parts = read.map { part in
            defer { table += (height + part.compression.lines - 1) / part.compression.lines * MemoryLayout<UInt64>.size }
            let channels = part.channels.map { channel in
                Channel(layer: places.firstIndex(of: channel.layer) ?? 0, lane: layers[channel.layer]?.firstIndex(of: channel.name) ?? 0, sample: channel.sample)
            }
            return Part(channels: channels, compression: part.compression, table: table)
        }
        try RenderingError.require(table <= data.count, .parameters)
        let texts = headers.joined().filter { attribute in attribute.type == "string" }.map { attribute in (attribute.name, String(decoding: attribute.value, as: UTF8.self)) }
        file = OpenEXR(
            width: width, height: height, layers: layers.map { name, channels in OpenEXR.Layer(name, channels: channels) },
            attributes: OrderedDictionary(texts, uniquingKeysWith: { first, _ in first }), compression: read[0].compression)
        (self.data, top, self.isMultipart) = (data, sides[1], isMultipart)
    }

    // --- [LINES]

    public func read(linesAtOnce: Int = 256, _ take: (Range<Int>, [[SIMD4<Float>]]) async throws(RenderingError) -> Void) async throws(RenderingError) {
        let step = max(1, linesAtOnce / OpenEXR.Compression.block.lines) * OpenEXR.Compression.block.lines
        try await stride(from: 0, to: file.height, by: step).async.forEach { start async throws(RenderingError) in
            let rows = start..<min(file.height, start + step)
            let blocks = parts.flatMap { part in stride(from: rows.lowerBound, to: rows.upperBound, by: part.compression.lines).map { first in (part: part, first: first) } }
            let read = try await blocks.concurrentMap { block throws(RenderingError) in (first: block.first, part: block.part, samples: try samples(of: block.part, from: block.first)) }
            var layers = file.layers.map { _ in [SIMD4<Float>](repeating: .zero, count: rows.count * file.width) }
            read.forEach { block in
                let lines = block.samples.count / (block.part.channels.count * file.width)
                block.part.channels.enumerated().forEach { index, channel in
                    (0..<lines).forEach { line in
                        let (source, target) = ((line * block.part.channels.count + index) * file.width, (block.first - rows.lowerBound + line) * file.width)
                        (0..<file.width).forEach { column in layers[channel.layer][target + column][channel.lane] = block.samples[source + column] }
                    }
                }
            }
            try await take(rows, layers)
        }
    }

    private func samples(of part: Part, from first: Int) throws(RenderingError) -> [Float] {
        let lines = min(part.compression.lines, file.height - first)
        var cursor = Cursor(data: data, place: Int(clamping: data.number(at: part.table + first / part.compression.lines * MemoryLayout<UInt64>.size, as: UInt64.self)))
        _ = try isMultipart ? cursor.word() : 0
        let (line, size) = (Int(try cursor.word()) - top, Int(try cursor.word()))
        let whole = lines * file.width * part.channels.reduce(0) { held, channel in held + channel.sample.size }
        let stored = try cursor.bytes(size)
        try RenderingError.require(line == first, .parameters)
        let bytes = try size == whole ? stored : Data(Array(stored).unpacked(to: whole))
        var place = 0
        return (0..<lines).flatMap { _ in
            part.channels.flatMap { channel in
                defer { place += file.width * channel.sample.size }
                return (0..<file.width).map { column in
                    switch channel.sample {
                    case .half: Float(Float16(bitPattern: bytes.number(at: place + 2 * column, as: UInt16.self)))
                    case .float: Float(bitPattern: bytes.number(at: place + 4 * column, as: UInt32.self))
                    case .whole: Float(bytes.number(at: place + 4 * column, as: UInt32.self))
                    }
                }
            }
        }
    }

    // --- [HEADERS]

    private static func header(_ cursor: inout Cursor) throws(RenderingError) -> [Attribute] {
        var held: [Attribute] = []
        while let attribute = try attribute(&cursor) { held.append(attribute) }
        return held
    }

    private static func attribute(_ cursor: inout Cursor) throws(RenderingError) -> Attribute? {
        switch try cursor.text() {
        case "": return nil
        case let name:
            let (type, size) = (try cursor.text(), try cursor.word())
            return Attribute(name: name, type: type, value: try cursor.bytes(Int(size)))
        }
    }

    private static func channel(_ list: inout Cursor) throws(RenderingError) -> (layer: String, name: String, sample: Sample)? {
        switch try list.text() {
        case "": return nil
        case let title:
            let (stated, _, across, down) = (try list.word(), try list.word(), try list.word(), try list.word())
            let (sample, split) = (Sample(rawValue: stated), title.lastIndex(of: "."))
            try RenderingError.require(across == 1 && down == 1, .parameters)
            return switch (sample, split) {
            case (let sample?, let split?): (String(title[..<split]), String(title[title.index(after: split)...]), sample)
            case (let sample?, nil): ("", title, sample)
            case (nil, _): throw .unreadable(nil)
            }
        }
    }

    private static func rank(_ channel: String) -> (Int, String) { (["R", "G", "B", "A", "X", "Y", "Z", "W"].firstIndex(of: channel) ?? .max, channel) }
}

private struct Cursor {
    let data: Data
    var place = 0

    mutating func bytes(_ count: Int) throws(RenderingError) -> Data {
        try RenderingError.require(count >= 0 && place >= 0 && count <= data.count - place, .parameters)
        defer { place += count }
        return data.subdata(in: data.startIndex + place..<data.startIndex + place + count)
    }

    mutating func word() throws(RenderingError) -> Int32 { try bytes(MemoryLayout<Int32>.size).number(as: Int32.self) }

    mutating func text() throws(RenderingError) -> String {
        let end = data[(data.startIndex + place)...].firstIndex(of: 0).map { end in end - data.startIndex - place }
        let held = try bytes(end ?? .max)
        place += 1
        return String(decoding: held, as: UTF8.self)
    }
}

extension Collection { fileprivate var nonempty: Self? { isEmpty ? nil : self } }

extension Data {
    fileprivate func number<Number: FixedWidthInteger>(at offset: Int = 0, as _: Number.Type) -> Number {
        Number(littleEndian: withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: offset, as: Number.self) })
    }
}

extension [UInt8] {
    fileprivate func unpacked(to count: Int) throws(RenderingError) -> Self {
        var changes = Self(repeating: 0, count: count)
        var length = uLongf(count)
        let status = unsafe uncompress(&changes, &length, self, uLong(self.count))
        try RenderingError.require(status == Z_OK && Int(length) == count, .parameters)
        (1..<Swift.max(count, 1)).forEach { index in changes[index] = changes[index - 1] &+ changes[index] &- 128 }
        let half = (count + 1) / 2
        return changes.indices.map { index in changes[index.isMultiple(of: 2) ? index / 2 : half + index / 2] }
    }
}
