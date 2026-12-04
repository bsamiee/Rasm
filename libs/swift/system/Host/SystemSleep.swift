import Dispatch
package import Foundation
import IOKit
import IOKit.pwr_mgt
package import Processes
package import SPI.IOKit
import Synchronization
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemSleep: Equatable, Sendable {
    package let sleepTime: Date?
    package let wakeTime: Date?
    package let wakeReason: String?
}

extension SystemSleep {
    package init() throws(HostFailure) {
        let reason: String?
        do throws(HostFailure) { reason = try String(sysctl: "kern.wakereason") } catch  where error.reason == .system(.noSuchFileOrDirectory) { reason = nil }
        try self.init(
            sleepTime: Self.time(of: "kern.sleeptime"),
            wakeTime: Self.time(of: "kern.waketime"),
            wakeReason: reason.flatMap { (text: String) -> String? in text.isEmpty ? nil : text },
        )
    }

    package static func powerChanges() -> some AsyncSequence<Result<PowerChange, HostFailure>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<PowerChange, HostFailure>>.makeStream()
        let registration = Registration(changes: continuation)
        registration.enqueue { (registration: isolated Registration) -> Void in registration.start() }
        continuation.onTermination = { (_: AsyncStream<Result<PowerChange, HostFailure>>.Continuation.Termination) -> Void in
            registration.enqueue { (registration: isolated Registration) -> Void in registration.power = nil }
        }
        return changes
    }

    package static func request() throws(HostFailure) {
        let connection: io_connect_t = IOPMFindPowerManagement(kIOMainPortDefault)
        guard connection != IO_OBJECT_NULL else { throw HostFailure(subject: "IOPMFindPowerManagement", reason: .absent) }
        defer { _ = IOServiceClose(connection) }
        let status: IOReturn = IOPMSleepSystem(connection)
        guard status == kIOReturnSuccess else { throw HostFailure(subject: "IOPMSleepSystem", reason: .mach(ProcessFailure.Status(kernel: status))) }
    }

    package static func assertions() throws(HostFailure) -> Set<String> {
        var status: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsStatus(&status)
        let reply: CFDictionary? = unsafe status?.takeRetainedValue()
        guard read == kIOReturnSuccess else { throw HostFailure(subject: "IOPMCopyAssertionsStatus", reason: .mach(ProcessFailure.Status(kernel: read))) }
        guard let reply else { throw HostFailure(subject: "IOPMCopyAssertionsStatus", reason: .absent) }
        guard let levels = reply as? [String: Int] else { throw HostFailure(subject: "IOPMCopyAssertionsStatus", reason: .unparsable(String(describing: reply))) }
        return Set(levels.filter { (assertion: (key: String, value: Int)) -> Bool in assertion.value != kIOPMAssertionLevelOff }.keys)
    }

    package static func assertions(of process: ProcessInstance) throws(HostFailure) -> [String: [String]] {
        var table: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsByProcess(&table)
        let reply: CFDictionary? = unsafe table?.takeRetainedValue()
        guard read == kIOReturnSuccess else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .mach(ProcessFailure.Status(kernel: read))) }
        guard let reply else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .absent) }
        guard let processes = reply as? [NSNumber: [[String: Any]]] else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .unparsable(String(describing: reply))) }
        let held: [(type: String, name: String, level: Int)] = try (processes[NSNumber(value: process.pid)] ?? []).map {
            (assertion: [String: Any]) throws(HostFailure) -> (type: String, name: String, level: Int) in
            switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                case (.some(let type as String), .some(let name as String), .some(let level as Int)): (type, name, level)
                case _: throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .unparsable(String(describing: assertion)))
            }
        }
        guard !process.hasExited else { throw HostFailure(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        return Dictionary(grouping: held.filter { (assertion: (type: String, name: String, level: Int)) -> Bool in assertion.level == kIOPMAssertionLevelOn }) {
            (assertion: (type: String, name: String, level: Int)) -> String in assertion.type
        }
        .mapValues { (assertions: [(type: String, name: String, level: Int)]) -> [String] in Set(assertions.map(\.name)).sorted() }
    }

    private static func time(of name: String) throws(HostFailure) -> Date? {
        let time: timeval = try sysctlValue(name, timeval())
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class PowerChange: Sendable {
    package let message: IOSystemPowerMessage
    private let rootDomain: RootDomain
    private let notification: Int?
    private let allowed = Atomic<Bool>(false)

    fileprivate init(message: IOSystemPowerMessage, rootDomain: RootDomain, notification: Int?) {
        (self.message, self.rootDomain, self.notification) = (message, rootDomain, notification)
    }

    deinit {
        _ = try? allow()
    }

    package func allow() throws(HostFailure) {
        guard let notification, !allowed.exchange(true, ordering: .relaxed) else { return }
        let status: IOReturn = IOAllowPowerChange(rootDomain.connection, notification)
        guard status == kIOReturnSuccess else { throw HostFailure(subject: "IOAllowPowerChange", reason: .mach(ProcessFailure.Status(kernel: status))) }
    }
}

private final class RootDomain: Sendable {
    let connection: io_connect_t

    init(connection: io_connect_t) {
        self.connection = connection
    }

    deinit {
        _ = IOServiceClose(connection)
    }
}

@safe private actor Registration {
    // --- [STATE]

    private let changes: AsyncStream<Result<PowerChange, HostFailure>>.Continuation
    private let queue = DispatchSerialQueue(label: String(reflecting: PowerChange.self))
    var power: Power?

    init(changes: AsyncStream<Result<PowerChange, HostFailure>>.Continuation) {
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
        changes.yield(.failure(HostFailure(subject: "IORegisterForSystemPower", reason: .absent)))
        changes.finish()
    }

    @safe struct Power: ~Copyable {
        let rootDomain: RootDomain
        let changes: AsyncStream<Result<PowerChange, HostFailure>>.Continuation
        let port: IONotificationPortRef
        let notifier: io_object_t

        init?(for registration: Registration) {
            var port: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let connection: io_connect_t = unsafe IORegisterForSystemPower(
                Unmanaged.passUnretained(registration).toOpaque(),
                &port,
                { (refcon: UnsafeMutableRawPointer?, _: io_service_t, message: UInt32, argument: UnsafeMutableRawPointer?) -> Void in
                    let notification = Int(bitPattern: argument)
                    unsafe refcon.map { (refcon: UnsafeMutableRawPointer) -> Registration in unsafe Unmanaged<Registration>.fromOpaque(refcon).takeUnretainedValue() }?
                        .assumeIsolated { (registration: isolated Registration) -> Void in registration.power?.receive(message, notification) }
                },
                &notifier,
            )
            guard connection != IO_OBJECT_NULL, let port = unsafe port else { return nil }
            unsafe IONotificationPortSetDispatchQueue(port, registration.queue)
            rootDomain = RootDomain(connection: connection)
            changes = registration.changes
            unsafe self.port = port
            self.notifier = notifier
        }

        deinit {
            var registered: io_object_t = notifier
            _ = unsafe IODeregisterForSystemPower(&registered)
            unsafe IONotificationPortDestroy(port)
        }

        func receive(_ message: IOMessage, _ notification: Int) {
            guard let message = IOSystemPowerMessage(rawValue: message) else { return }
            let awaited: Int? =
                switch message {
                    case .canSleep, .willSleep: notification
                    case .willNotSleep, .willPowerOn, .hasPoweredOn: nil
                    @unknown default: nil
                }
            changes.yield(.success(PowerChange(message: message, rootDomain: rootDomain, notification: awaited)))
        }
    }
}
