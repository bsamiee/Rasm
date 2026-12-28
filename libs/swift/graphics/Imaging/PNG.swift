internal import Compression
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
        let kinds: [UInt8] = [0, 4, 2, 6]
        let header = UInt32(width).stored + UInt32(height).stored + Data([isDeep ? 16 : 8, kinds[channels - 1], 0, 0, 0])
        let scale = pixelsPerMeter == 0 ? Data() : Data.chunk("pHYs", pixelsPerMeter.stored + pixelsPerMeter.stored + Data([1]))
        let texts = text.map { key, value in
            value.utf8.allSatisfy { byte in byte < 0x80 }
                ? Data.chunk("tEXt", Data(key.utf8) + Data([0]) + Data(value.utf8)) : Data.chunk("iTXt", Data(key.utf8) + Data(count: 5) + Data(value.utf8))
        }
        let parts: [Data] = [Self.signature, .chunk("IHDR", header), isColor ? .chunk("sRGB", Data([0])) : Data(), scale] + texts + [.chunk("IDAT", Data([0x78, 0x9C]))]
        return parts.reduce(into: Data()) { held, part in held.append(part) }
    }

    fileprivate static let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
}

public actor PNGWriter {
    private let picture: PNG
    private let file: FileHandle
    private let packing: OutputFilter
    private var above: [UInt8]
    private var check = unsafe adler32(0, nil, 0)
    private var lines = 0

    public init(_ picture: PNG, to url: URL) throws(RenderingError) {
        try RenderingError.require(picture.width > 0 && picture.height > 0 && (1...4).contains(picture.channels), .parameters)
        (self.picture, above) = (picture, Array(repeating: 0, count: picture.width * picture.step))
        (file, packing) = try RenderingError.bridging(as: RenderingError.unwritten) {
            try picture.opening.write(to: url)
            let file = try FileHandle(forWritingTo: url)
            _ = try file.seekToEnd()
            let packing = try OutputFilter(.compress, using: .zlib) { packed in
                switch packed {
                case let packed?: try file.write(contentsOf: Data.chunk("IDAT", packed))
                case nil: ()
                }
            }
            return (file, packing)
        }
    }

    // --- [ROWS]

    public func append(_ samples: [UInt16]) throws(RenderingError) {
        let bytes = picture.isDeep ? samples.map(\.bigEndian).withUnsafeBytes { bytes in unsafe Array(bytes) } : samples.map(UInt8.init(truncatingIfNeeded:))
        let (length, step) = (picture.width * picture.step, picture.step)
        let rows = bytes.count / length
        try RenderingError.require(bytes.count == rows * length && lines + rows <= picture.height, .parameters)
        let held = above + bytes
        let filtered = (1..<rows + 1).flatMap { row -> [UInt8] in
            [4]
                + (0..<length).map { place -> UInt8 in
                    let at = row * length + place
                    let (left, corner) = place < step ? (0, 0) : (Int(held[at - step]), Int(held[at - length - step]))
                    return held[at] &- UInt8(Self.nearest(left, Int(held[at - length]), corner))
                }
        }
        (above, lines, check) = (Array(held.suffix(length)), lines + rows, unsafe adler32(check, filtered, uInt(filtered.count)))
        try RenderingError.bridging(as: RenderingError.unwritten) {
            try packing.write(filtered)
            switch lines == picture.height {
            case true:
                try packing.finalize()
                try file.write(contentsOf: Data.chunk("IDAT", UInt32(truncatingIfNeeded: check).stored) + Data.chunk("IEND", Data()))
                try file.close()
            case false: ()
            }
        }
    }

    private static func nearest(_ left: Int, _ above: Int, _ corner: Int) -> Int {
        let guess = left + above - corner
        let (across, down, slanted) = (abs(guess - left), abs(guess - above), abs(guess - corner))
        return across <= down && across <= slanted ? left : down <= slanted ? above : corner
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PNG {
    public static func text(in data: Data) -> [String: String] {
        let chunks = sequence(state: data.starts(with: signature) ? signature.count : data.count) { place -> (type: Data, content: Data)? in
            let length = data.count - place < 12 ? nil : Int(data.number(at: place))
            return length.flatMap { length in
                let content = place + 8..<min(data.count, place + 8 + length)
                defer { place = content.upperBound + 4 }
                return (data.subdata(in: place + 4..<place + 8), data.subdata(in: content))
            }
        }
        let texts = chunks.prefix { chunk in chunk.type != Data("IDAT".utf8) }.compactMap { chunk -> (String, String)? in
            let parts = chunk.content.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
            let text: Data? =
                switch (String(decoding: chunk.type, as: UTF8.self), parts.last) {
                case ("tEXt", let text?): text
                case ("iTXt", let stated?) where stated.first == 0: stated.dropFirst(2).split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false).dropFirst(2).first
                default: nil
                }
            return parts.count == 2 ? text.map { text in (parts[0].latinText, text.latinText) } : nil
        }
        return Dictionary(texts) { first, _ in first }
    }
}

extension Data {
    fileprivate static func chunk(_ type: String, _ content: Data) -> Data {
        let body = Data(type.utf8) + content
        let check = unsafe body.withUnsafeBytes { bytes in unsafe crc32(0, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(body.count)) }
        return UInt32(content.count).stored + body + UInt32(truncatingIfNeeded: check).stored
    }

    fileprivate var latinText: String { String(validating: self, as: UTF8.self) ?? String(map { byte in Character(Unicode.Scalar(byte)) }) }

    fileprivate func number(at place: Int) -> UInt32 { unsafe withUnsafeBytes { bytes in unsafe UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)) } }
}

extension UInt32 { fileprivate var stored: Data { Swift.withUnsafeBytes(of: bigEndian) { bytes in unsafe Data(bytes) } } }
