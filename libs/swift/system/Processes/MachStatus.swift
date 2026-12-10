package import Darwin
package import Errors
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct MachStatus: Error, Equatable, Sendable, StatusCode, CustomNSError, LocalizedError {
    package let code: kern_return_t

    package init(_ code: kern_return_t) {
        self.code = code
    }

    package static var errorDomain: String { NSMachErrorDomain }

    package var errorCode: Int { Int(code) }

    package var name: String {
        unsafe mach_error_string(code).map { message in unsafe String(cString: message) } ?? String(code)
    }
}
