internal import Compression
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import Rendering
internal import zlib

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PNG: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var channels: Int
    public var isDeep: Bool = false
    public var isColor: Bool = false
    public var pixelsPerMeter: UInt32 = 0
    public var text: OrderedDictionary<String, String> = [:]

    fileprivate var step: Int { channels * (isDeep ? 2 : 1) }

    fileprivate var opening: Data {
        get throws(RenderingError) {
            let sides = 1...Int(Int32.max)
            try RenderingError.require(sides.contains(width) && sides.contains(height) && (1...4).contains(channels), .parameters)
            let kinds: [UInt8] = [0, 4, 2, 6]
            let header = UInt32(width).stored + UInt32(height).stored + Data([isDeep ? 16 : 8, kinds[channels - 1], 0, 0, 0])
            let color = try isColor ? [Data.chunk("sRGB", Data([0]))] : []
            let scale = try pixelsPerMeter == 0 ? [] : [Data.chunk("pHYs", pixelsPerMeter.stored + pixelsPerMeter.stored + Data([1]))]
            let texts = try text.elements.map { key, value throws(RenderingError) in
                let name = try RenderingError.require(key.data(using: .isoLatin1), or: .unmet(.parameters))
                let printable = name.allSatisfy { byte in (32...126).contains(byte) || byte >= 161 }
                try RenderingError.require((1...79).contains(name.count) && printable && name.first != 32 && name.last != 32 && !key.contains("  ") && !value.utf8.contains(0), .parameters)
                return try value.utf8.allSatisfy { byte in byte < 0x80 } ? Data.chunk("tEXt", name + Data([0]) + Data(value.utf8)) : Data.chunk("iTXt", name + Data(count: 5) + Data(value.utf8))
            }
            let parts = [Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), try .chunk("IHDR", header)] + color + scale + texts + [try .chunk("IDAT", Data([0x78, 0x9C]))]
            return Data(parts.joined())
        }
    }
}

public actor PNGWriter {
    private let picture: PNG
    private var stream: PNGStream?
    private var above: [UInt8]
    private var filtered: [UInt8] = []
    private var check = adler32(0, nil, 0)
    private var lines = 0

    public init(_ picture: PNG, to url: URL) throws(RenderingError) {
        stream = try PNGStream(picture.opening, to: url)
        (self.picture, above) = (picture, Array(repeating: 0, count: picture.width * picture.step))
    }

    public func append(_ samples: [UInt16]) throws(RenderingError) {
        let (across, length, step) = (picture.width * picture.channels, picture.width * picture.step, picture.step)
        let rows = samples.count / across
        try RenderingError.require(rows > 0 && samples.count == rows * across && rows <= picture.height - lines, .parameters)
        let (isDeep, held) = (picture.isDeep, above)
        func code(_ place: Int) -> Int {
            let at = place - length
            func sample() -> UInt16 { isDeep ? samples[at / 2].bigEndian >> (8 * (at % 2)) : samples[at] }
            return Int(at < 0 ? held[place] : UInt8(truncatingIfNeeded: sample()))
        }
        filtered.removeAll(keepingCapacity: true)
        filtered.reserveCapacity(rows * (length + 1))
        (1...rows).forEach { row in
            filtered.append(4)
            (0..<length).forEach { column in
                let place = row * length + column
                let (left, corner) = column < step ? (0, 0) : (code(place - step), code(place - length - step))
                filtered.append(UInt8(truncatingIfNeeded: code(place) - Self.nearest(left, code(place - length), corner)))
            }
        }
        let writing = try RenderingError.require(stream.take(), or: .unwritten(nil))
        try writing.write(filtered)
        (0..<length).forEach { column in above[column] = UInt8(code(rows * length + column)) }
        (lines, check) = (lines + rows, unsafe adler32_z(check, filtered, filtered.count))
        switch lines {
        case picture.height: try writing.finish(with: check)
        default: stream = writing
        }
    }

    private static func nearest(_ left: Int, _ above: Int, _ corner: Int) -> Int {
        let guess = left + above - corner
        let (across, down, slanted) = (abs(guess - left), abs(guess - above), abs(guess - corner))
        return across <= down && across <= slanted ? left : down <= slanted ? above : corner
    }
}

private final class PNGStream {
    let url: URL
    let staging: StagingFolder
    let file: FileHandle
    let packing: OutputFilter

    init(_ opening: Data, to url: URL) throws(RenderingError) {
        let staging = try StagingFolder(beside: url.deletingLastPathComponent())
        (self.url, self.staging) = (url, staging)
        (file, packing) = try RenderingError.bridging(as: RenderingError.unwritten) {
            let staged = staging.url.appending(component: url.lastPathComponent)
            try opening.write(to: staged)
            let file = try FileHandle(forWritingTo: staged)
            _ = try file.seekToEnd()
            let packing = try OutputFilter(.compress, using: .zlib) { packed in
                let chunk = try packed.map { packed throws(RenderingError) in try Data.chunk("IDAT", packed) }
                try file.write(contentsOf: chunk ?? Data())
            }
            return (file, packing)
        }
    }

    deinit { try? file.close() }

    func write(_ rows: [UInt8]) throws(RenderingError) { try RenderingError.bridging(as: RenderingError.unwritten) { try packing.write(rows) } }

    func finish(with check: uLong) throws(RenderingError) {
        try RenderingError.bridging(as: RenderingError.unwritten) {
            try packing.finalize()
            try file.write(contentsOf: Data.chunk("IDAT", UInt32(truncatingIfNeeded: check).stored) + Data.chunk("IEND", Data()))
            try file.close()
        }
        try publish(staging.url.appending(component: url.lastPathComponent), at: url)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data {
    fileprivate static func chunk(_ type: String, _ content: Data) throws(RenderingError) -> Data {
        let length = try RenderingError.require(Int32(exactly: content.count), or: .unmet(.capacity(content.count, limit: Int(Int32.max))))
        let body = Data(type.utf8) + content
        let check = unsafe body.withUnsafeBytes { bytes in unsafe crc32_z(0, bytes.bindMemory(to: Bytef.self).baseAddress, body.count) }
        return UInt32(length).stored + body + UInt32(truncatingIfNeeded: check).stored
    }
}

extension UInt32 { fileprivate var stored: Data { Swift.withUnsafeBytes(of: bigEndian) { bytes in unsafe Data(bytes) } } }
