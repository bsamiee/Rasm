internal import Darwin
internal import MemberwiseInit
internal import Runtime
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StackFrame: Codable, Hashable, Sendable, CustomStringConvertible {
    public let image: String?
    public let imageOffset: UInt64
    @Init(default: nil) public let symbol: String?
    @Init(default: nil) public let symbolLocation: UInt64?

    package init(address: UInt) {
        var info = unsafe Dl_info()
        _ = unsafe dladdr(UnsafeRawPointer(bitPattern: address), &info)
        let start = { (pointer: UnsafeMutableRawPointer?) in UInt64(address - min(address, UInt(bitPattern: pointer))) }
        unsafe self.init(
            image: info.dli_fname.flatMap { path in unsafe FilePath(platformString: path).lastComponent?.string }, imageOffset: start(info.dli_fbase),
            symbol: info.dli_sname.map { name in unsafe String(cString: name) }, symbolLocation: info.dli_sname.map { _ in unsafe start(info.dli_saddr) })
    }

    public var function: String? { symbol.map { symbol in (try? demangle(symbol)) ?? symbol } }

    public var description: String {
        [image.map { name in "\(name) +" }, "0x\(String(imageOffset, radix: 16))", function, symbolLocation.map { offset in "+ \(offset)" }].compactMap(\.self).joined(separator: " ")
    }
}
