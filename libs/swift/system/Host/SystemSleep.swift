import CasePathsCore
import Dispatch
package import Foundation
import IOKit
import IOKit.pwr_mgt
package import Processes
import SPI.IOKit
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemSleep: Equatable, Sendable {
    package let sleepTime: Date?
    package let wakeTime: Date?
    package let wakeReason: String?
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class PowerChange: Sendable {
    private let rootDomain: RootDomain
    private let notification: Int

    fileprivate init(rootDomain: RootDomain, notification: Int) {
        (self.rootDomain, self.notification) = (rootDomain, notification)
    }

    deinit {
        rootDomain.allow(notification)
    }
}

private final class RootDomain: Sendable {
    let connection: io_connect_t
    let changes: AsyncStream<Result<PowerChange, ProcessFailure>>.Continuation

    init(connection: io_connect_t, changes: AsyncStream<Result<PowerChange, ProcessFailure>>.Continuation) {
        (self.connection, self.changes) = (connection, changes)
    }

    deinit {
        _ = IOServiceClose(connection)
    }

    func allow(_ notification: Int) {
        let status: IOReturn = IOAllowPowerChange(connection, notification)
        guard status != kIOReturnSuccess else { return }
        changes.yield(.failure(ProcessFailure(subject: "IOAllowPowerChange", reason: .mach(ProcessFailure.Status(kernel: status)))))
    }
}

@safe private actor Registration {
    // --- [STATE]

    private let changes: AsyncStream<Result<PowerChange, ProcessFailure>>.Continuation
    private let queue = DispatchSerialQueue(label: String(reflecting: PowerChange.self))
    var power: Power?

    init(changes: AsyncStream<Result<PowerChange, ProcessFailure>>.Continuation) {
        self.changes = changes
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [LIFECYCLE]

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Registration) -> Void) {
        queue.async { [self] in assumeIsolated(work) }
    }

    func start() {
        power = Power(for: self)
        guard power == nil else { return }
        changes.yield(.failure(ProcessFailure(subject: "IORegisterForSystemPower", reason: .notFound)))
        changes.finish()
    }

    @safe struct Power: ~Copyable {
        let rootDomain: RootDomain
        let port: IONotificationPortRef
        let notifier: io_object_t

        init?(for registration: Registration) {
            var port: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let connection: io_connect_t = unsafe IORegisterForSystemPower(
                Unmanaged.passUnretained(registration).toOpaque(),
                &port,
                { (refcon: UnsafeMutableRawPointer?, _: io_service_t, message: UInt32, argument: UnsafeMutableRawPointer?) -> Void in
                    let notification: Int = Int(bitPattern: argument)
                    unsafe refcon.map { (refcon: UnsafeMutableRawPointer) -> Registration in unsafe Unmanaged<Registration>.fromOpaque(refcon).takeUnretainedValue() }?
                        .assumeIsolated { (registration: isolated Registration) -> Void in registration.power?.receive(message, notification) }
                },
                &notifier,
            )
            guard connection != IO_OBJECT_NULL, let port = unsafe port else { return nil }
            unsafe IONotificationPortSetDispatchQueue(port, registration.queue)
            rootDomain = RootDomain(connection: connection, changes: registration.changes)
            unsafe self.port = port
            self.notifier = notifier
        }

        deinit {
            var registered: io_object_t = notifier
            _ = unsafe IODeregisterForSystemPower(&registered)
            unsafe IONotificationPortDestroy(port)
        }

        func receive(_ message: IOMessage, _ notification: Int) {
            switch message {
                case kIOMessageCanSystemSleep: rootDomain.allow(notification)
                case kIOMessageSystemWillSleep: rootDomain.changes.yield(.success(PowerChange(rootDomain: rootDomain, notification: notification)))
                case _: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemSleep {
    package init() throws(ProcessFailure) {
        let reason: String?
        do throws(ProcessFailure) { reason = try String(sysctl: "kern.wakereason") } catch where error.reason[case: \.system] == .noSuchFileOrDirectory { reason = nil }
        try self.init(
            sleepTime: Self.time(of: "kern.sleeptime"),
            wakeTime: Self.time(of: "kern.waketime"),
            wakeReason: reason.flatMap { (text: String) -> String? in text.isEmpty ? nil : text },
        )
    }

    package static func powerChanges() -> some AsyncSequence<Result<PowerChange, ProcessFailure>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<PowerChange, ProcessFailure>>.makeStream()
        let registration = Registration(changes: continuation)
        registration.enqueue { (registration: isolated Registration) -> Void in registration.start() }
        continuation.onTermination = { (_: AsyncStream<Result<PowerChange, ProcessFailure>>.Continuation.Termination) -> Void in
            registration.enqueue { (registration: isolated Registration) -> Void in registration.power = nil }
        }
        return changes
    }

    package static func request() throws(ProcessFailure) {
        let connection: io_connect_t = IOPMFindPowerManagement(kIOMainPortDefault)
        guard connection != IO_OBJECT_NULL else { throw ProcessFailure(subject: "IOPMFindPowerManagement", reason: .notFound) }
        defer { _ = IOServiceClose(connection) }
        let status: IOReturn = IOPMSleepSystem(connection)
        guard status == kIOReturnSuccess else { throw ProcessFailure(subject: "IOPMSleepSystem", reason: .mach(ProcessFailure.Status(kernel: status))) }
    }

    package static func assertions() throws(ProcessFailure) -> Set<String> {
        var status: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsStatus(&status)
        let levels: [String: Int] = unsafe status?.takeRetainedValue() as? [String: Int] ?? [:]
        guard read == kIOReturnSuccess else { throw ProcessFailure(subject: "IOPMCopyAssertionsStatus", reason: .mach(ProcessFailure.Status(kernel: read))) }
        return Set(levels.filter { (assertion: (key: String, value: Int)) -> Bool in assertion.value != kIOPMAssertionLevelOff }.keys)
    }

    private static func time(of name: String) throws(ProcessFailure) -> Date? {
        let time: timeval = try sysctl(name, as: timeval.self)
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }
}
