private import Algorithms
public import Compression
private import Darwin
private import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum DocumentFormat: Sendable {
    case json(encoder: JSONEncoder = JSONEncoder(), decoder: JSONDecoder = JSONDecoder(), endsWithNewline: Bool = false)
    case propertyList(encoder: PropertyListEncoder = PropertyListEncoder(), decoder: PropertyListDecoder = PropertyListDecoder())
    indirect case compressed(Self, using: compression_algorithm)

    func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws(any Error) -> Value {
        switch self {
        case .json(_, let decoder, _): try decoder.decode(type, from: data)
        case .propertyList(_, let decoder): try decoder.decode(type, from: data)
        case .compressed(let format, let algorithm): try format.decode(type, from: Self.transform(data, .decompress, using: algorithm))
        }
    }

    func encode(_ value: some Encodable) throws(any Error) -> Data {
        switch self {
        case .json(let encoder, _, let newline):
            var data = try encoder.encode(value)
            data.append(contentsOf: newline ? [UInt8(ascii: "\n")] : [])
            return data
        case .propertyList(let encoder, _): return try encoder.encode(value)
        case .compressed(let format, let algorithm): return try Self.transform(format.encode(value), .compress, using: algorithm)
        }
    }

    private static func transform(_ data: Data, _ operation: FilterOperation, using algorithm: compression_algorithm) throws(any Error) -> Data {
        switch algorithm {
        case COMPRESSION_LZ4_RAW, COMPRESSION_LZBITMAP, COMPRESSION_LZMESH, COMPRESSION_LZRAVEN:
            let capacity = data.count + max(data.count, Int(getpagesize()))
            return try unsafe data.withUnsafeBytes { source in
                let input = try unsafe FilterError.require(source.bindMemory(to: UInt8.self).baseAddress, or: .invalidData)
                let sizes = sequence(first: capacity) { size in Int(exactly: UInt(size) * 2) }
                let result = try sizes.firstNonNil { size -> Data? in
                    var output = Data(count: size)
                    let count = try unsafe output.withUnsafeMutableBytes { buffer in
                        let destination = try unsafe FilterError.require(buffer.bindMemory(to: UInt8.self).baseAddress, or: .invalidState)
                        return switch operation {
                        case .compress: unsafe compression_encode_buffer(destination, size, input, source.count, nil, algorithm)
                        case .decompress: unsafe compression_decode_buffer(destination, size, input, source.count, nil, algorithm)
                        @unknown default: throw FilterError.invalidState
                        }
                    }
                    try FilterError.require(count > 0, .invalidData)
                    switch (operation, count) {
                    case (.decompress, size): return nil
                    default:
                        output.count = count
                        return output
                    }
                }
                return try FilterError.require(result, or: .invalidData)
            }
        default:
            let codec = try FilterError.require(Compression.Algorithm(rawValue: algorithm), or: .invalidState)
            var output = Data()
            let filter = try OutputFilter(operation, using: codec) { output.append($0 ?? Data()) }
            try filter.write(data)
            try filter.finalize()
            return output
        }
    }
}

@MemberwiseInit(.public) public struct CodableFile<Value: Codable & Sendable>: Sendable {
    @Init(label: "_") public let url: URL
    @Init(default: DocumentFormat.json()) public let format: DocumentFormat
    @Init(default: FilePermissions.ownerReadWrite) public let permissions: FilePermissions
    @Init(default: URL.Durability.ordered) public let durability: URL.Durability
    @Init(default: nil) public let maximumBytes: Int?
    @Init(default: 3) public let attempts: Int

    public func read() throws(FileError) -> Value? { try snapshot()?.value.get() }

    public func snapshot(reusing previous: (value: Value, revision: Stat.Revision)? = nil) throws(FileError) -> (value: Result<Value, FileError>, revision: Stat.Revision)? {
        let path = try url.localPath
        let cached = previous.map { entry in (Result<Value, FileError>.success(entry.value), entry.revision) }
        return try url.readRegularFile(reusing: cached, maximumBytes: maximumBytes, attempts: attempts) { data in
            Result { () throws(FileError) in try FileError.catching(at: path) { try format.decode(Value.self, from: data) } }
        }
    }

    @discardableResult public func write(_ value: Value, replacing condition: URL.Replacement = .any) throws(FileError) -> Stat.Revision {
        let written = try commit(value, replacing: condition)
        try written.warning?.raise()
        return written.status.revision
    }

    package func commit(_ value: Value, replacing condition: URL.Replacement, preservingVersion: Bool = false) throws(FileError) -> (status: Stat, warning: FileError?) {
        let path = try url.localPath
        let data = try FileError.catching(at: path) { try format.encode(value) }
        try FileError.require(data.count <= (maximumBytes ?? Int.max), .system(.fileTooLarge, at: path))
        return try url.replaceContents(data, permissions: permissions, durability: durability, replacing: condition, preservingVersion: preservingVersion)
    }

    public func update<Output>(_ revise: (Value?) throws(any Error) -> (value: Value, output: Output)) throws(FileError) -> (output: Output, warning: FileError?) {
        let path = try url.localPath
        return try FileError.catching(at: path) {
            let updated = try (0..<max(0, attempts)).firstNonNil { attempt -> (Output, FileError?)? in
                let current = try snapshot()
                let revised = try revise(current?.value.get())
                do throws(FileError) { return try (revised.output, commit(revised.value, replacing: .matching(current?.revision)).warning) } catch where error.isContention && attempt + 1 < attempts {
                    return nil
                }
            }
            return try FileError.require(updated, or: .system(.invalidArgument, at: path))
        }
    }
}
