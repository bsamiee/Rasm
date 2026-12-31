@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Darwin
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct HostCalls: Sendable {
    static let live = Self()

    var localPID = getpid()
    var instance: @Sendable (pid_t) throws(Errno) -> ProcessInstance = { pid throws(Errno) in try ProcessInstance(of: pid) }
    var presence: @Sendable (ProcessInstance) throws(Errno) -> ProcessInstance.Presence = { process throws(Errno) in try process.presence() }
    var exit: @Sendable (ProcessInstance) async throws(Errno) -> Void = { process async throws(Errno) in _ = try await process.waitForExit() }
    var processes: @Sendable (AXUIElement) -> (reported: pid_t?, actual: pid_t?) = { element in (element.process, element.actualProcess) }
    var setTimeout: @Sendable (AXUIElement, Float) -> AXError = { element, seconds in AXUIElementSetMessagingTimeout(element, seconds) }
    var copyAttributes: @Sendable (AXUIElement, CFArray, inout CFArray?) -> AXError = { element, names, output in unsafe AXUIElementCopyMultipleAttributeValues(element, names, [], &output) }
    var observers = SharedObserver.Pool.shared
}
