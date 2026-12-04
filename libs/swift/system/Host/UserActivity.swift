package import CoreGraphics
import Foundation
package import IOKit.pwr_mgt
package import Processes
import SPI.CoreGraphics

// --- [SERVICES] ------------------------------------------------------------------------

package struct UserActivity: ~Copyable, Sendable {
    private let name: String
    private let type: IOPMUserActiveType
    private var assertion: IOPMAssertionID

    package init(name: String, type: IOPMUserActiveType) throws(ProcessFailure) {
        (self.name, self.type, assertion) = (name, type, IOPMAssertionID(kIOPMNullAssertionID))
        try declare()
    }

    deinit {
        _ = IOPMAssertionRelease(assertion)
    }

    package mutating func declare() throws(ProcessFailure) {
        let status: IOReturn = unsafe IOPMAssertionDeclareUserActivity(name as CFString, type, &assertion)
        guard status == kIOReturnSuccess else { throw ProcessFailure(subject: name, reason: .mach(ProcessFailure.Status(kernel: status))) }
    }

    package static func idleTime(since eventType: CGEventType = kCGAnyInputEventType) -> Duration {
        .seconds(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: eventType))
    }
}
