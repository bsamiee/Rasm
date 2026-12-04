import CustomDump
import Darwin
import Foundation
import Host
import IOKit.pwr_mgt
import Processes
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemSleepTests {
    @Test
    func listsThePowerAssertionItsProcessHoldsByTypeAndNameUntilReleased() throws {
        let current = try ProcessInstance(of: getpid())
        let name = "\(Self.self) \(UUID())"
        var assertion: IOPMAssertionID = 0
        try #require(
            unsafe IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &assertion) == kIOReturnSuccess
        )
        let held: Bool = try SystemSleep.assertions(of: current)[kIOPMAssertionTypePreventUserIdleSystemSleep, default: []].contains(name)
        IOPMAssertionRelease(assertion)
        let released: Bool = try SystemSleep.assertions(of: current)[kIOPMAssertionTypePreventUserIdleSystemSleep, default: []].contains(name)
        expectNoDifference([held, released], [true, false])
    }
}
