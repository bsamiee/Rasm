package import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCError: Error, Codable, Equatable, CustomStringConvertible {
    package let code: Int
    let message: String
    let data: JSONValue?

    package init(code: Int, message: String, data: JSONValue? = nil) { (self.code, self.message, self.data) = (code, message, data) }

    package var description: String { "\(code) \(message)" }
}
