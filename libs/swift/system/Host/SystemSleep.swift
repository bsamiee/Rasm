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
    package struct Assertion: ~Copyable, Sendable {
        package enum Kind: Sendable {
            case preventUserIdleSystemSleep
            case preventUserIdleDisplaySleep
            case preventSystemSleep
            case custom(String)

            var rawValue: CFString {
                switch self {
                    case .preventUserIdleSystemSleep: kIOPMAssertionTypePreventUserIdleSystemSleep as CFString
                    case .preventUserIdleDisplaySleep: kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
                    case .preventSystemSleep: kIOPMAssertionTypePreventSystemSleep as CFString
                    case .custom(let type): type as CFString
                }
            }
        }

        private let id: IOPMAssertionID

        package init(_ kind: Kind, reason: String) throws(HostFailure) {
            var created = IOPMAssertionID(kIOPMNullAssertionID)
            let status: IOReturn = unsafe IOPMAssertionCreateWithName(kind.rawValue, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &created)
            guard status == kIOReturnSuccess else { throw HostFailure(subject: reason, reason: .mach(ProcessFailure.Status(kernel: status))) }
            id = created
        }

        deinit {
            _ = IOPMAssertionRelease(id)
        }
    }

    package final class PowerChange: Sendable {
        package let message: IOSystemPowerMessage
        private let rootDomain: RootDomain
        private let notification: Int?
        private let allowed = Atomic<Bool>(false)

        fileprivate init(message: IOSystemPowerMessage, rootDomain: RootDomain, notification: Int?) {
            (self.message, self.rootDomain, self.notification) = (message, rootDomain, notification)
        }

        deinit {
            if let notification, !allowed.exchange(true, ordering: .relaxed) {
                _ = IOAllowPowerChange(rootDomain.connection, notification)
            }
        }

        package func allow() throws(HostFailure) {
            guard let notification, !allowed.exchange(true, ordering: .relaxed) else { return }
            let status: IOReturn = IOAllowPowerChange(rootDomain.connection, notification)
            guard status == kIOReturnSuccess else { throw HostFailure(subject: "IOAllowPowerChange", reason: .mach(ProcessFailure.Status(kernel: status))) }
        }
    }

    package let sleepTime: Date?
    package let wakeTime: Date?
    package let wakeReason: String?
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class RootDomain: Sendable {
    let connection: io_connect_t

    init(connection: io_connect_t) {
        self.connection = connection
    }

    deinit {
        _ = IOServiceClose(connection)
    }
}

@safe private actor Receiver {
    // --- [STATE]

    private let changes: AsyncStream<Result<SystemSleep.PowerChange, HostFailure>>.Continuation
    private let queue = DispatchSerialQueue(label: String(reflecting: SystemSleep.PowerChange.self))
    var registration: Registration?

    init(changes: AsyncStream<Result<SystemSleep.PowerChange, HostFailure>>.Continuation) {
        self.changes = changes
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [LIFECYCLE]

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Receiver) -> Void) {
        queue.async { [self] in assumeIsolated(work) }
    }

    func start() {
        registration = Registration(for: self)
        guard registration == nil else { return }
        changes.yield(.failure(HostFailure(subject: "IORegisterForSystemPower", reason: .absent)))
        changes.finish()
    }

    @safe struct Registration: ~Copyable {
        let rootDomain: RootDomain
        let changes: AsyncStream<Result<SystemSleep.PowerChange, HostFailure>>.Continuation
        let port: IONotificationPortRef
        let notifier: io_object_t

        init?(for receiver: Receiver) {
            var port: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let connection: io_connect_t = unsafe IORegisterForSystemPower(
                Unmanaged.passUnretained(receiver).toOpaque(),
                &port,
                { refcon, _, message, argument in
                    let notification = Int(bitPattern: argument)
                    unsafe refcon.map { refcon in unsafe Unmanaged<Receiver>.fromOpaque(refcon).takeUnretainedValue() }?
                        .assumeIsolated { receiver in receiver.registration?.receive(message, notification) }
                },
                &notifier,
            )
            guard connection != IO_OBJECT_NULL, let port = unsafe port else {
                if notifier != IO_OBJECT_NULL { _ = unsafe IODeregisterForSystemPower(&notifier) }
                if connection != IO_OBJECT_NULL { _ = IOServiceClose(connection) }
                if let port = unsafe port { unsafe IONotificationPortDestroy(port) }
                return nil
            }
            unsafe IONotificationPortSetDispatchQueue(port, receiver.queue)
            rootDomain = RootDomain(connection: connection)
            changes = receiver.changes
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
            changes.yield(.success(SystemSleep.PowerChange(message: message, rootDomain: rootDomain, notification: awaited)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemSleep {
    package init() throws(HostFailure) {
        let reason: String?
        do throws(HostFailure) { reason = try Sysctl.string("kern.wakereason") } catch  where error.reason == .system(.noSuchFileOrDirectory) { reason = nil }
        try self.init(
            sleepTime: Self.time(of: "kern.sleeptime"),
            wakeTime: Self.time(of: "kern.waketime"),
            wakeReason: reason.flatMap { text in text.isEmpty ? nil : text },
        )
    }

    package static func powerChanges() -> some AsyncSequence<Result<PowerChange, HostFailure>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<PowerChange, HostFailure>>.makeStream()
        let receiver = Receiver(changes: continuation)
        receiver.enqueue { receiver in receiver.start() }
        continuation.onTermination = { _ in
            receiver.enqueue { receiver in receiver.registration = nil }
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
        guard let levels = reply as? [String: Int] else { throw HostFailure(subject: "IOPMCopyAssertionsStatus", reason: .malformed(String(describing: reply))) }
        return Set(levels.filter { assertion in assertion.value != kIOPMAssertionLevelOff }.keys)
    }

    package static func assertions(of process: ProcessInstance) throws(HostFailure) -> [String: [String]] {
        var table: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsByProcess(&table)
        let reply: CFDictionary? = unsafe table?.takeRetainedValue()
        guard read == kIOReturnSuccess else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .mach(ProcessFailure.Status(kernel: read))) }
        guard let reply else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .absent) }
        guard let processes = reply as? [NSNumber: [[String: Any]]] else { throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: reply))) }
        let held: [(type: String, name: String, level: Int)] = try (processes[NSNumber(value: process.pid)] ?? []).map { assertion throws(HostFailure) in
            switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                case (.some(let type as String), .some(let name as String), .some(let level as Int)): (type, name, level)
                default: throw HostFailure(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: assertion)))
            }
        }
        guard !process.hasExited else { throw HostFailure(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        return Dictionary(grouping: held.filter { assertion in assertion.level == kIOPMAssertionLevelOn }, by: \.type)
            .mapValues { assertions in Set(assertions.map(\.name)).sorted() }
    }

    private static func time(of name: String) throws(HostFailure) -> Date? {
        let time: timeval = try Sysctl.value(name, timeval())
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }
}
