public import Darwin
@_exported public import DarwinC.IOMessage
internal import Dispatch
public import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
package import Processes
internal import Synchronization
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemSleep: Equatable, Sendable {
    public enum Acknowledgment: Equatable, Sendable { case automatic, manual }

    public struct Assertion: ~Copyable, Sendable {
        public enum Kind: Sendable {
            case preventUserIdleSystemSleep
            case preventUserIdleDisplaySleep
            case preventSystemSleep
            case custom(String)

            var rawValue: String {
                switch self {
                case .preventUserIdleSystemSleep: kIOPMAssertionTypePreventUserIdleSystemSleep
                case .preventUserIdleDisplaySleep: kIOPMAssertionTypePreventUserIdleDisplaySleep
                case .preventSystemSleep: kIOPMAssertionTypePreventSystemSleep
                case .custom(let type): type
                }
            }
        }

        private let id: IOPMAssertionID

        public init(_ kind: Kind, reason: String, timeout: Duration? = nil) throws(DomainError<HostReason>) {
            let base: [String: Any] = [kIOPMAssertionTypeKey: kind.rawValue, kIOPMAssertionNameKey: reason]
            let properties: [String: Any] =
                switch timeout {
                case nil: base
                case let duration? where duration > .zero: base.merging([kIOPMAssertionTimeoutKey: duration / .seconds(1)]) { _, seconds in seconds }
                case let duration?: throw .init(subject: kIOPMAssertionTimeoutKey, reason: .malformed(String(describing: duration)))
                }
            var created = IOPMAssertionID(kIOPMNullAssertionID)
            let status: IOReturn = unsafe IOPMAssertionCreateWithProperties(properties as CFDictionary, &created)
            switch status {
            case kIOReturnSuccess: id = created
            default: throw DomainError<HostReason>(subject: reason, reason: .mach(MachStatus(status)))
            }
        }

        deinit { _ = IOPMAssertionRelease(id) }
    }

    public final class PowerChange: Sendable {
        private enum Response {
            case allow
            case veto

            var subject: String {
                switch self {
                case .allow: "IOAllowPowerChange"
                case .veto: "IOCancelPowerChange"
                }
            }
        }

        private enum State {
            case informational
            case pending(allow: @Sendable () -> IOReturn, veto: (@Sendable () -> IOReturn)?)
            case answered(Response)
        }

        public let message: IOSystemPowerMessage
        private let acknowledgment: Mutex<State>

        init(message: IOSystemPowerMessage, vetoAction: (@Sendable () -> IOReturn)? = nil, allowAction: (@Sendable () -> IOReturn)?) {
            self.message = message
            acknowledgment = Mutex(allowAction.map { action in .pending(allow: action, veto: vetoAction) } ?? .informational)
        }

        deinit {
            let allow: (@Sendable () -> IOReturn)? = acknowledgment.withLock { state in
                switch state {
                case let .pending(allow, _): allow
                case .informational, .answered: nil
                }
            }
            _ = allow?()
        }

        public func allow() throws(DomainError<HostReason>) { try respond(.allow) }

        public func vetoIdleSleep() throws(DomainError<HostReason>) { try respond(.veto) }

        private func respond(_ response: Response) throws(DomainError<HostReason>) {
            try acknowledgment.withLock { state throws(DomainError<HostReason>) in
                switch (state, response) {
                case (.informational, .allow): break
                case let (.answered(previous), _) where previous == response: break
                case let (.pending(allow, veto), _):
                    let action = response == .allow ? allow : veto
                    switch action?() {
                    case kIOReturnSuccess: state = .answered(response)
                    case let status?: throw .init(subject: response.subject, reason: .mach(MachStatus(status)))
                    case nil: throw .init(subject: response.subject, reason: .unsupported)
                    }
                case (.informational, .veto), (.answered, _): throw .init(subject: response.subject, reason: .unsupported)
                }
            }
        }
    }

    public let sleepTime: Date?
    public let wakeTime: Date?
    public let wakeReason: String?
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class RootDomain: Sendable {
    let connection: io_connect_t

    init(connection: io_connect_t) { self.connection = connection }

    deinit { _ = IOServiceClose(connection) }
}

@safe private actor Receiver {
    // --- [STATE]

    private let changes: AsyncStream<Result<SystemSleep.PowerChange, DomainError<HostReason>>>.Continuation
    private let acknowledgment: SystemSleep.Acknowledgment
    private let queue = DispatchSerialQueue(label: String(reflecting: SystemSleep.PowerChange.self))
    var registration: Registration?

    init(changes: AsyncStream<Result<SystemSleep.PowerChange, DomainError<HostReason>>>.Continuation, acknowledgment: SystemSleep.Acknowledgment) {
        self.changes = changes
        self.acknowledgment = acknowledgment
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [LIFECYCLE]

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Receiver) -> Void) { queue.async { [self] in assumeIsolated(work) } }

    func start() {
        registration = Registration(for: self)
        switch registration {
        case nil:
            changes.yield(.failure(DomainError<HostReason>(subject: "IORegisterForSystemPower", reason: .absent)))
            changes.finish()
        case .some: break
        }
    }

    @safe struct Registration: ~Copyable {
        let rootDomain: RootDomain
        let changes: AsyncStream<Result<SystemSleep.PowerChange, DomainError<HostReason>>>.Continuation
        let port: IONotificationPortRef
        let notifier: io_object_t

        init?(for receiver: Receiver) {
            var port: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let connection: io_connect_t = unsafe IORegisterForSystemPower(
                Unmanaged.passUnretained(receiver).toOpaque(), &port,
                { refcon, _, message, argument in
                    let notification = Int(bitPattern: argument)
                    unsafe refcon.map { refcon in unsafe Unmanaged<Receiver>.fromOpaque(refcon).takeUnretainedValue() }?.assumeIsolated { receiver in
                        receiver.registration?.receive(message, notification, acknowledgment: receiver.acknowledgment)
                    }
                }, &notifier)
            switch (connection, unsafe port) {
            case (IO_OBJECT_NULL, _), (_, nil):
                switch notifier {
                case IO_OBJECT_NULL: break
                default: _ = unsafe IODeregisterForSystemPower(&notifier)
                }
                _ = (connection == IO_OBJECT_NULL ? nil : connection).map(IOServiceClose)
                _ = unsafe port.map { port in unsafe IONotificationPortDestroy(port) }
                return nil
            case let (connection, port?):
                unsafe IONotificationPortSetDispatchQueue(port, receiver.queue)
                rootDomain = RootDomain(connection: connection)
                changes = receiver.changes
                unsafe self.port = port
                self.notifier = notifier
            }
        }

        deinit {
            var registered: io_object_t = notifier
            _ = unsafe IODeregisterForSystemPower(&registered)
            unsafe IONotificationPortDestroy(port)
        }

        func receive(_ rawMessage: IOMessage, _ notification: Int, acknowledgment: SystemSleep.Acknowledgment) {
            _ = IOSystemPowerMessage(rawValue: rawMessage).map { message in
                let domain = rootDomain
                let allowAction: (@Sendable () -> IOReturn)? =
                    switch message {
                    case .canSleep, .willSleep: { IOAllowPowerChange(domain.connection, notification) }
                    case .willNotSleep, .willPowerOn, .hasPoweredOn: nil
                    }
                let vetoAction: (@Sendable () -> IOReturn)? =
                    switch (acknowledgment, message) {
                    case (.manual, .canSleep): { IOCancelPowerChange(domain.connection, notification) }
                    default: nil
                    }
                let change = SystemSleep.PowerChange(message: message, vetoAction: vetoAction, allowAction: allowAction)
                switch acknowledgment {
                case .manual: break
                case .automatic: do throws(DomainError<HostReason>) { try change.allow() } catch { changes.yield(.failure(error)) }
                }
                changes.yield(.success(change))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemSleep {
    public init() throws(DomainError<HostReason>) { try self.init(sleepTime: Self.time(of: "kern.sleeptime"), wakeTime: Self.time(of: "kern.waketime"), wakeReason: Self.readWakeReason()) }

    private static func readWakeReason() throws(DomainError<HostReason>) -> String? {
        do throws(DomainError<HostReason>) {
            let text = try Sysctl.string("kern.wakereason")
            return text.isEmpty ? nil : text
        } catch  where error.reason == .system(.noSuchFileOrDirectory) { return nil }
    }

    public static func powerChanges(acknowledgment: Acknowledgment = .automatic) -> some AsyncSequence<Result<PowerChange, DomainError<HostReason>>, Never> & Sendable {
        let (changes, continuation) = AsyncStream<Result<PowerChange, DomainError<HostReason>>>.makeStream()
        let receiver = Receiver(changes: continuation, acknowledgment: acknowledgment)
        continuation.onTermination = { _ in receiver.enqueue { receiver in receiver.registration = nil } }
        receiver.enqueue { receiver in receiver.start() }
        return changes
    }

    public static func request() throws(DomainError<HostReason>) {
        switch IOPMFindPowerManagement(kIOMainPortDefault) {
        case IO_OBJECT_NULL: throw DomainError<HostReason>(subject: "IOPMFindPowerManagement", reason: .absent)
        case let connection:
            defer { _ = IOServiceClose(connection) }
            switch IOPMSleepSystem(connection) {
            case kIOReturnSuccess: break
            case let status: throw DomainError<HostReason>(subject: "IOPMSleepSystem", reason: .mach(MachStatus(status)))
            }
        }
    }

    public static func assertions() throws(DomainError<HostReason>) -> Set<String> {
        let table = try unsafe readAssertions("IOPMCopyAssertionsStatus", IOPMCopyAssertionsStatus)
        return try parseAssertionsStatus(table)
    }

    package static func parseAssertionsStatus(_ reply: Any) throws(DomainError<HostReason>) -> Set<String> {
        switch reply as? [String: Int] {
        case let levels?: Set(levels.filter { assertion in assertion.value != kIOPMAssertionLevelOff }.keys)
        case nil: throw DomainError<HostReason>(subject: "IOPMCopyAssertionsStatus", reason: .malformed(String(describing: reply)))
        }
    }

    public static func assertions(of pid: pid_t) throws(DomainError<HostReason>) -> [String: [String]] {
        let process = try DomainError<HostReason>.catching(subject: String(pid), as: HostReason.system) { () throws(Errno) in try ProcessInstance(of: pid) }
        return try assertions(of: process)
    }

    package static func assertions(of process: ProcessInstance) throws(DomainError<HostReason>) -> [String: [String]] {
        try process.read(exited: DomainError<HostReason>(subject: process.rawValue, reason: .system(.noSuchProcess))) { () throws(DomainError<HostReason>) in
            let table = try unsafe readAssertions("IOPMCopyAssertionsByProcess", IOPMCopyAssertionsByProcess)
            return try parseAssertionsByProcess(table, pid: process.pid)
        }
    }

    private static func readAssertions(_ subject: String, _ read: (UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn) throws(DomainError<HostReason>) -> CFDictionary {
        var output: Unmanaged<CFDictionary>?
        let status = unsafe read(&output)
        let reply = unsafe output?.takeRetainedValue()
        return switch (status, reply) {
        case (kIOReturnSuccess, let table?): table
        case (kIOReturnSuccess, nil): throw DomainError<HostReason>(subject: subject, reason: .absent)
        default: throw DomainError<HostReason>(subject: subject, reason: .mach(MachStatus(status)))
        }
    }

    package static func parseAssertionsByProcess(_ reply: Any, pid: pid_t) throws(DomainError<HostReason>) -> [String: [String]] {
        switch reply as? [NSNumber: [[String: Any]]] {
        case nil: throw DomainError<HostReason>(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: reply)))
        case let processes?:
            let held: [(type: String, name: String, level: Int)] = try (processes[NSNumber(value: pid)] ?? []).map { assertion throws(DomainError<HostReason>) in
                switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                case (.some(let type as String), .some(let name as String), .some(let level as Int)): (type, name, level)
                default: throw DomainError<HostReason>(subject: "IOPMCopyAssertionsByProcess", reason: .malformed(String(describing: assertion)))
                }
            }
            return Dictionary(grouping: held.filter { assertion in assertion.level == kIOPMAssertionLevelOn }, by: \.type).mapValues { assertions in Set(assertions.map(\.name)).sorted() }
        }
    }

    private static func time(of name: String) throws(DomainError<HostReason>) -> Date? {
        let time: timeval = try Sysctl.value(name, as: timeval.self)
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }
}
