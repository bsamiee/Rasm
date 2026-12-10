package import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

package struct JSONRPCError: Error, Codable, Equatable, CustomStringConvertible {
    package let code: Int
    package let message: String
    package let data: JSONValue?

    package init(code: Int, message: String, data: JSONValue? = nil) {
        (self.code, self.message, self.data) = (code, message, data)
    }

    package var description: String { "\(code) \(message)" }
}
