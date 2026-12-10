public import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

public struct JSONRPCError: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        (self.code, self.message, self.data) = (code, message, data)
    }

    public var description: String { "\(code) \(message)" }
}
