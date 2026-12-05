package import CasePaths
package import Concurrency
package import Encoding
import Foundation
package import Processes
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct HostFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case absent
        case size(expected: Int, read: Int)
        case unparsable(String)
        case system(Errno)
        case mach(ProcessFailure.Status)
        case notify(DarwinNotification.Failure)
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .system(let error as any Error), .notify(let error as any Error): [NSUnderlyingErrorKey: error]
            case .absent, .size, .unparsable, .mach: [:]
        }
    }
}
