import AsyncAlgorithms
import Concurrency
package import CoreGraphics
import Foundation
package import IOKit.pwr_mgt
import Processes
import SPI.CoreGraphics
import SPI.IOKit

// --- [SERVICES] ------------------------------------------------------------------------

package struct UserActivity: ~Copyable, Sendable {
    private let name: String
    private let type: IOPMUserActiveType
    private var assertion: IOPMAssertionID

    package init(name: String, type: IOPMUserActiveType) throws(HostFailure) {
        (self.name, self.type, assertion) = (name, type, IOPMAssertionID(kIOPMNullAssertionID))
        try declare()
    }

    deinit {
        _ = IOPMAssertionRelease(assertion)
    }

    package mutating func declare() throws(HostFailure) {
        let status: IOReturn = unsafe IOPMAssertionDeclareUserActivity(name as CFString, type, &assertion)
        guard status == kIOReturnSuccess else { throw HostFailure(subject: name, reason: .mach(ProcessFailure.Status(kernel: status))) }
    }

    package static func idleTime(since eventType: CGEventType = kCGAnyInputEventType) -> Duration {
        .seconds(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: eventType))
    }

    package static func changes() throws(HostFailure) -> some AsyncSequence<Result<Bool, HostFailure>, Never> & Sendable {
        let changed: AsyncStream<Void>
        do throws(DarwinNotification.Failure) {
            changed = try DarwinNotification(name: kIOUserActivityNotifyName).notifications()
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        return chain([()].async, changed)
            .map { (_: Void) -> Result<Bool, HostFailure> in
                Result { () throws(DarwinNotification.Failure) -> Bool in try DarwinNotification(name: kIOUserActivityNotifyName).state == UInt64(kIOUserIsActive) }
                    .mapError { (error: DarwinNotification.Failure) -> HostFailure in HostFailure(subject: String(describing: Self.self), reason: .notify(error)) }
            }
            .removeDuplicates()
    }
}
