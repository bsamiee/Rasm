internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Runtime
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StackFrame: Codable, Hashable, Sendable, CustomStringConvertible {
    public let image: String?
    public let imageOffset: UInt64
    @Init(default: nil) public let symbol: String?
    @Init(default: nil) public let symbolLocation: UInt64?
    @Init(default: nil) public let imageUUID: UUID?
    @Init(default: nil) public let imagePath: String?
    @Init(default: nil) public let sourceFile: String?
    @Init(default: nil) public let sourceLine: Int?

    public init(address: UInt) {
        var info = unsafe Dl_info()
        switch unsafe UnsafeRawPointer(bitPattern: address) {
        case let pointer? where unsafe dladdr(pointer, &info) != 0:
            let path = unsafe info.dli_fname.map { path in unsafe FilePath(platformString: path) }
            func offset(from start: UnsafeMutableRawPointer) -> UInt64? {
                let base = UInt(bitPattern: start)
                return base <= address ? UInt64(address - base) : nil
            }
            unsafe self.init(
                image: path?.lastComponent?.string, imageOffset: info.dli_fbase.flatMap(offset) ?? UInt64(address), symbol: info.dli_sname.map { name in unsafe String(cString: name) },
                symbolLocation: info.dli_saddr.flatMap(offset), imagePath: path?.string)
        default: self.init(image: nil, imageOffset: UInt64(address))
        }
    }

    public init?(_ frame: SymbolicatedBacktrace.Frame, images: ImageMap) {
        let instruction = frame.captured.adjustedProgramCounter
        let binary = images.indexOfImage(at: instruction).map { index in images[index] }
        let base = binary.flatMap { image in UInt64(image.baseAddress) } ?? 0
        switch (frame.captured, UInt64(instruction)) {
        case (.omittedFrames, _), (.truncated, _): return nil
        case (_, let address?) where base <= address:
            let identifier = binary?.uniqueID.flatMap { bytes in bytes.count == MemoryLayout<uuid_t>.size ? bytes.withUnsafeBytes { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) } : nil
            }
            let symbol = frame.symbol
            self.init(
                image: binary?.name ?? symbol?.imageName, imageOffset: address - base, symbol: symbol?.rawName, symbolLocation: symbol.flatMap { symbol in UInt64(exactly: symbol.offset) },
                imageUUID: identifier, imagePath: binary?.path, sourceFile: symbol?.sourceLocation?.path, sourceLine: symbol?.sourceLocation?.line)
        default: return nil
        }
    }

    public var demangledSymbol: Result<String, DemanglingError>? { symbol.map { name in Result { () throws(DemanglingError) in try demangle(name) } } }

    public var function: String? { demangledSymbol?.success ?? symbol }

    public var description: String {
        let binary = image ?? imagePath.flatMap { path in FilePath(path).lastComponent?.string } ?? imageUUID?.uuidString
        let source = sourceFile.map { file in sourceLine.map { line in "\(file):\(line)" } ?? file }
        return [binary.map { name in "\(name) +" }, "0x\(String(imageOffset, radix: 16))", function, symbolLocation.map { offset in "+ \(offset)" }, source].compactMap(\.self).joined(separator: " ")
    }
}
