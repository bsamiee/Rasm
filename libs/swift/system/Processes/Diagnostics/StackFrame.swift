internal import MemberwiseInit
internal import Runtime

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct StackFrame: Codable, Hashable, Sendable, CustomStringConvertible {
    public let image: String?
    public let imageOffset: UInt64
    @Init(default: nil) public let symbol: String?
    @Init(default: nil) public let symbolLocation: UInt64?

    public var function: String? {
        symbol.map { symbol in
            switch Result(catching: { () throws(DemanglingError) in try demangle(symbol) }) {
            case .success(let name): name
            case .failure: symbol
            }
        }
    }

    public var description: String {
        [image.map { name in "\(name) +" }, "0x\(String(imageOffset, radix: 16))", function, symbolLocation.map { offset in "+ \(offset)" }].compactMap(\.self).joined(separator: " ")
    }
}
