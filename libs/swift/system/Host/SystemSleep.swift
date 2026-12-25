internal import CDarwin.IOMessage
internal import Concurrency
public import Darwin
internal import Dispatch
internal import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import MemberwiseInit
package import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSleep: Equatable, Sendable {
    public enum Acknowledgment: Equatable, Sendable {
        case automatic
        case manual
    }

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

        public init(_ kind: Kind, reason: String, timeout: Duration? = nil) throws(HostError) {
            let base: [String: Any] = [kIOPMAssertionTypeKey: kind.rawValue, kIOPMAssertionNameKey: reason]
            let properties: [String: Any] =
                switch timeout {
                case nil: base
                case let duration? where duration > .zero: base.merging([kIOPMAssertionTimeoutKey: duration / .seconds(1)]) { _, seconds in seconds }
                case let duration?: throw .outOfRange(.assertion(reason), duration / .seconds(1))
                }
            var created = IOPMAssertionID(kIOPMNullAssertionID)
            let status: IOReturn = unsafe IOPMAssertionCreateWithProperties(properties as CFDictionary, &created)
            switch status {
            case kIOReturnSuccess: id = created
            default: throw HostError.mach(.assertion(reason), MachStatus(status))
            }
        }

        deinit { _ = IOPMAssertionRelease(id) }
    }

    public final class PowerChange: Sendable {
        public enum Message: Equatable, Hashable, Sendable {
            case canSleep
            case willNotSleep
            case willSleep
            case willPowerOn
            case hasPoweredOn

            fileprivate init(_ native: IOSystemPowerMessage) {
                self =
                    switch native {
                    case .canSleep: .canSleep
                    case .willNotSleep: .willNotSleep
                    case .willSleep: .willSleep
                    case .willPowerOn: .willPowerOn
                    case .hasPoweredOn: .hasPoweredOn
                    }
            }
        }

        private enum Response {
            case allow
            case veto

            var query: HostQuery {
                switch self {
                case .allow: .allowPowerChange
                case .veto: .cancelPowerChange
                }
            }
        }

        private enum State {
            case pending(allow: @Sendable () -> IOReturn, veto: (@Sendable () -> IOReturn)?)
            case answered(Response)
        }

        public let message: Message
        private let acknowledgment: Mutex<State>

        init(message: Message, vetoAction: (@Sendable () -> IOReturn)? = nil, allowAction: (@Sendable () -> IOReturn)?) {
            self.message = message
            acknowledgment = Mutex(allowAction.map { action in .pending(allow: action, veto: vetoAction) } ?? .answered(.allow))
        }

        deinit {
            let allow: (@Sendable () -> IOReturn)? = acknowledgment.withLock { state in
                switch state {
                case .pending(let allow, _): allow
                case .answered: nil
                }
            }
            _ = allow?()
        }

        public func allow() throws(HostError) { try respond(.allow) }

        public func vetoIdleSleep() throws(HostError) { try respond(.veto) }

        private func respond(_ response: Response) throws(HostError) {
            try acknowledgment.withLock { state throws(HostError) in
                switch (state, response) {
                case (.answered(let previous), _) where previous == response: ()
                case (.pending(let allow, let veto), _):
                    let action = response == .allow ? allow : veto
                    switch action?() {
                    case kIOReturnSuccess: state = .answered(response)
                    case let status?: throw .mach(response.query, MachStatus(status))
                    case nil: throw .unsupported(response.query)
                    }
                case (.answered, _): throw .unsupported(response.query)
                }
            }
        }
    }

    public let sleepTime: Date?
    public let wakeTime: Date?
    public let wakeReason: String?
}

extension SystemSleep {
    public init() throws(HostError) { try self.init(sleepTime: Self.time(of: "kern.sleeptime"), wakeTime: Self.time(of: "kern.waketime"), wakeReason: Self.readWakeReason()) }

    private static func readWakeReason() throws(HostError) -> String? {
        do throws(HostError) {
            let text = try Sysctl("kern.wakereason").string()
            return text.isEmpty ? nil : text
        } catch {
            return switch error {
            case .system(_, .noSuchFileOrDirectory): nil
            default: throw error
            }
        }
    }

    private static func time(of name: String) throws(HostError) -> Date? {
        let time = try Sysctl(name).value(as: timeval.self)
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }

    public static func powerChanges(acknowledgment: Acknowledgment = .automatic) -> some AsyncSequence<Result<PowerChange, HostError>, HostError> & Sendable {
        let (changes, continuation) = ThrowingStream<Result<PowerChange, HostError>, HostError>.makeStream()
        let receiver = Receiver(changes: continuation, acknowledgment: acknowledgment)
        continuation.onTermination = { _ in receiver.enqueue { receiver in receiver.registration = nil } }
        receiver.enqueue { receiver in receiver.start() }
        return changes
    }

    public static func declareUserActivity(reason: String, remote: Bool = false) throws(HostError) {
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        switch unsafe IOPMAssertionDeclareUserActivity(reason as CFString, remote ? kIOPMUserActiveRemote : kIOPMUserActiveLocal, &id) {
        case kIOReturnSuccess: ()
        case let status: throw .mach(.assertion(reason), MachStatus(status))
        }
    }

    public static func request() throws(HostError) {
        switch IOPMFindPowerManagement(kIOMainPortDefault) {
        case IO_OBJECT_NULL: throw HostError.absent(.powerManagement)
        case let connection:
            defer { _ = IOServiceClose(connection) }
            switch IOPMSleepSystem(connection) {
            case kIOReturnSuccess: ()
            case let status: throw HostError.mach(.sleepSystem, MachStatus(status))
            }
        }
    }

    public static func assertions() throws(HostError) -> Set<String> {
        let table = try unsafe readAssertions(.assertionsStatus, IOPMCopyAssertionsStatus)
        return try parseAssertionsStatus(table)
    }

    private static func parseAssertionsStatus(_ reply: Any) throws(HostError) -> Set<String> {
        switch reply as? [String: Int] {
        case let levels?: Set(levels.filter { assertion in assertion.value != kIOPMAssertionLevelOff }.keys)
        case nil: throw HostError.mistyped(.assertionsStatus, CFGetTypeID(reply as CFTypeRef))
        }
    }

    public static func assertions(of pid: pid_t) throws(HostError) -> [String: [String]] {
        let process = try HostError.catching(ProcessInstance(of: pid)) { .system(.process(pid), $0) }
        return try assertions(of: process)
    }

    package static func assertions(of process: ProcessInstance) throws(HostError) -> [String: [String]] {
        try process.read(exited: HostError.system(.process(process.pid), .noSuchProcess)) { () throws(HostError) in
            try parseAssertionsByProcess(unsafe readAssertions(.assertionsByProcess, IOPMCopyAssertionsByProcess), pid: process.pid)
        }
    }

    private static func readAssertions(_ query: HostQuery, _ read: (UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn) throws(HostError) -> CFDictionary {
        var output: Unmanaged<CFDictionary>?
        let status = unsafe read(&output)
        let reply = unsafe output?.takeRetainedValue()
        return switch (status, reply) {
        case (kIOReturnSuccess, let table?): table
        case (kIOReturnSuccess, nil): throw HostError.absent(query)
        default: throw HostError.mach(query, MachStatus(status))
        }
    }

    private static func parseAssertionsByProcess(_ reply: Any, pid: pid_t) throws(HostError) -> [String: [String]] {
        switch reply as? [NSNumber: [[String: Any]]] {
        case nil: throw HostError.mistyped(.assertionsByProcess, CFGetTypeID(reply as CFTypeRef))
        case let processes?:
            let held: [(type: String, name: String, level: Int)] = try (processes[NSNumber(value: pid)] ?? []).map { assertion throws(HostError) in
                switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                case (.some(let type as String), .some(let name as String), .some(let level as Int)): (type, name, level)
                default: throw HostError.mistyped(.assertionsByProcess, CFGetTypeID(assertion as CFTypeRef))
                }
            }
            return Dictionary(grouping: held.filter { assertion in assertion.level == kIOPMAssertionLevelOn }, by: \.type).mapValues { assertions in Set(assertions.map(\.name)).sorted() }
        }
    }
}

@MemberwiseInit(.fileprivate) private final class RootDomain: Sendable {
    fileprivate let connection: io_connect_t

    deinit { _ = IOServiceClose(connection) }
}

@safe private actor Receiver {
    @safe struct Registration: ~Copyable {
        let rootDomain: RootDomain
        let changes: ThrowingStream<Result<SystemSleep.PowerChange, HostError>, HostError>.Continuation
        let port: IONotificationPortRef
        let notifier: io_object_t

        init(for receiver: Receiver) throws(HostError) {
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
            switch unsafe port {
            case nil: throw .absent(.systemPowerRegistration)
            case let port?:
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
            switch IOSystemPowerMessage(rawValue: rawMessage).map(SystemSleep.PowerChange.Message.init) {
            case nil: ()
            case let message?:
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
                case .manual: ()
                case .automatic: do throws(HostError) { try change.allow() } catch { changes.yield(.failure(error)) }
                }
                changes.yield(.success(change))
            }
        }
    }

    private let changes: ThrowingStream<Result<SystemSleep.PowerChange, HostError>, HostError>.Continuation
    private let acknowledgment: SystemSleep.Acknowledgment
    private let queue = DispatchSerialQueue(label: String(reflecting: SystemSleep.PowerChange.self))
    var registration: Registration?

    init(changes: ThrowingStream<Result<SystemSleep.PowerChange, HostError>, HostError>.Continuation, acknowledgment: SystemSleep.Acknowledgment) {
        self.changes = changes
        self.acknowledgment = acknowledgment
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated func enqueue(_ work: @escaping @Sendable (isolated Receiver) -> Void) { queue.async { [self] in assumeIsolated(work) } }

    func start() { do throws(HostError) { registration = try Registration(for: self) } catch { changes.finish(throwing: error) } }
}
