internal import DarwinMacros
import Dispatch
import Errors
package import Foundation
import IOKit
import IOKit.pwr_mgt
package import Processes
import Synchronization
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemSleep: Equatable, Sendable {
    package enum PowerMessage: Equatable, Sendable {
        case canSleep
        case willNotSleep
        case willSleep
        case willPowerOn
        case hasPoweredOn

        fileprivate init?(rawValue: IOMessage) {
            switch rawValue {
                case rasm_io_system_power_message_can_sleep.rawValue: self = .canSleep
                case rasm_io_system_power_message_will_not_sleep.rawValue: self = .willNotSleep
                case rasm_io_system_power_message_will_sleep.rawValue: self = .willSleep
                case rasm_io_system_power_message_will_power_on.rawValue: self = .willPowerOn
                case rasm_io_system_power_message_has_powered_on.rawValue: self = .hasPoweredOn
                default: return nil
            }
        }
    }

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

        package init(_ kind: Kind, reason: String) throws(HostError) {
            var created = IOPMAssertionID(kIOPMNullAssertionID)
            let status: IOReturn = unsafe IOPMAssertionCreateWithName(kind.rawValue, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &created)
            guard status == kIOReturnSuccess else { throw HostError(subject: reason, reason: .mach(MachStatus(status))) }
            id = created
        }

        deinit {
            _ = IOPMAssertionRelease(id)
        }
    }

    package final class PowerChange: Sendable {
        package let message: PowerMessage
        private let allowAction: (@Sendable () -> IOReturn)?
        private let allowed = Atomic<Bool>(false)

        init(message: PowerMessage, allowAction: (@Sendable () -> IOReturn)?) {
            (self.message, self.allowAction) = (message, allowAction)
        }

        deinit {
            if let allowAction, !allowed.exchange(true, ordering: .relaxed) {
                _ = allowAction()
            }
        }

        package func allow() throws(HostError) {
            guard let allowAction, !allowed.exchange(true, ordering: .relaxed) else { return }
            let status: IOReturn = allowAction()
            guard status == kIOReturnSuccess else { throw HostError(subject: "IOAllowPowerChange", reason: .mach(MachStatus(status))) }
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

    private let changes: AsyncStream<Result<SystemSleep.PowerChange, HostError>>.Continuation
    private let queue = DispatchSerialQueue(label: String(reflecting: SystemSleep.PowerChange.self))
    var registration: Registration?

    init(changes: AsyncStream<Result<SystemSleep.PowerChange, HostError>>.Continuation) {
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
        changes.yield(.failure(HostError(subject: "IORegisterForSystemPower", reason: .absent)))
        changes.finish()
    }

    @safe struct Registration: ~Copyable {
        let rootDomain: RootDomain
        let changes: AsyncStream<Result<SystemSleep.PowerChange, HostError>>.Continuation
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
            guard let message = SystemSleep.PowerMessage(rawValue: message) else { return }
            let domain = rootDomain
            let allowAction: (@Sendable () -> IOReturn)? =
                switch message {
                    case .canSleep, .willSleep: { IOAllowPowerChange(domain.connection, notification) }
                    case .willNotSleep, .willPowerOn, .hasPoweredOn: nil
                }
            changes.yield(.success(SystemSleep.PowerChange(message: message, allowAction: allowAction)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemSleep {
    package init() throws(HostError) {
        let reason: String? =
            switch Result(catching: { () throws(HostError) in try Sysctl.string("kern.wakereason") }) {
                case .success(let text): text
                case .failure(let error) where error.reason == .system(.noSuchFileOrDirectory): nil
                case .failure(let error): throw error
            }
        try self.init(
            sleepTime: Self.time(of: "kern.sleeptime"),
            wakeTime: Self.time(of: "kern.waketime"),
            wakeReason: reason.flatMap { text in text.isEmpty ? nil : text },
        )
    }

    package static func powerChanges() -> some AsyncSequence<Result<PowerChange, HostError>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<PowerChange, HostError>>.makeStream()
        let receiver = Receiver(changes: continuation)
        receiver.enqueue { receiver in receiver.start() }
        continuation.onTermination = { _ in
            receiver.enqueue { receiver in receiver.registration = nil }
        }
        return changes
    }

    package static func request() throws(HostError) {
        let connection: io_connect_t = IOPMFindPowerManagement(kIOMainPortDefault)
        guard connection != IO_OBJECT_NULL else { throw HostError(subject: "IOPMFindPowerManagement", reason: .absent) }
        defer { _ = IOServiceClose(connection) }
        let status: IOReturn = IOPMSleepSystem(connection)
        guard status == kIOReturnSuccess else { throw HostError(subject: "IOPMSleepSystem", reason: .mach(MachStatus(status))) }
    }

    package static func assertions() throws(HostError) -> Set<String> {
        var status: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsStatus(&status)
        let reply: CFDictionary? = unsafe status?.takeRetainedValue()
        guard read == kIOReturnSuccess else { throw HostError(subject: "IOPMCopyAssertionsStatus", reason: .mach(MachStatus(read))) }
        guard let reply else { throw HostError(subject: "IOPMCopyAssertionsStatus", reason: .absent) }
        return try parseAssertionsStatus(reply)
    }

    package static func parseAssertionsStatus(_ reply: Any) throws(HostError) -> Set<String> {
        guard let levels = reply as? [String: Int] else {
            throw HostError(subject: "IOPMCopyAssertionsStatus", reason: .malformed(String(describing: reply)))
        }
        return Set(levels.filter { assertion in assertion.value != kIOPMAssertionLevelOff }.keys)
    }

    package static func assertions(of process: ProcessInstance) throws(HostError) -> [String: [String]] {
        var table: Unmanaged<CFDictionary>?
        let read: IOReturn = unsafe IOPMCopyAssertionsByProcess(&table)
        let reply: CFDictionary? = unsafe table?.takeRetainedValue()
        guard read == kIOReturnSuccess else { throw HostError(subject: "IOPMCopyAssertionsByProcess", reason: .mach(MachStatus(read))) }
        guard let reply else { throw HostError(subject: "IOPMCopyAssertionsByProcess", reason: .absent) }
        let grouped = try parseAssertionsByProcess(reply, pid: process.pid)
        guard !process.hasExited else { throw HostError(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        return grouped
    }

    package static func parseAssertionsByProcess(_ reply: Any, pid: pid_t) throws(HostError) -> [String: [String]] {
        guard let processes = reply as? [NSNumber: [[String: Any]]] else {
            throw HostError(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: reply)))
        }
        let held: [(type: String, name: String, level: Int)] = try (processes[NSNumber(value: pid)] ?? []).map { assertion throws(HostError) in
            switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                case (.some(let type as String), .some(let name as String), .some(let level as Int)): (type, name, level)
                default: throw HostError(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: assertion)))
            }
        }
        return Dictionary(grouping: held.filter { assertion in assertion.level == kIOPMAssertionLevelOn }, by: \.type)
            .mapValues { assertions in Set(assertions.map(\.name)).sorted() }
    }

    private static func time(of name: String) throws(HostError) -> Date? {
        let time: timeval = try Sysctl.value(name, timeval())
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }
}
