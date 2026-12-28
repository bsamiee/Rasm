internal import CDarwin.IOMessage
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
public import Processes
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSleep: Equatable, Sendable {
    public struct Assertion: ~Copyable, Sendable {
        public struct Kind: RawRepresentable, Codable, CodingKeyRepresentable, Hashable, Sendable {
            public static let preventUserIdleSystemSleep = Self(rawValue: kIOPMAssertionTypePreventUserIdleSystemSleep)
            public static let preventUserIdleDisplaySleep = Self(rawValue: kIOPMAssertionTypePreventUserIdleDisplaySleep)
            public static let preventSystemSleep = Self(rawValue: kIOPMAssertionTypePreventSystemSleep)

            public let rawValue: String

            public init(rawValue: String) { self.rawValue = rawValue }
        }

        private let id: IOPMAssertionID

        public init(_ kind: Kind, reason: String, timeout: Duration? = nil) throws(HostError) {
            let base: [String: Any] = [kIOPMAssertionTypeKey: kind.rawValue, kIOPMAssertionNameKey: reason]
            let properties: [String: Any] =
                switch timeout.map({ limit in limit / .seconds(1) }) {
                case nil: base
                case let seconds? where seconds > 0: base.merging([kIOPMAssertionTimeoutKey: seconds]) { _, limit in limit }
                case let seconds?: throw .outOfRange(.assertion(reason), seconds)
                }
            var created = IOPMAssertionID(kIOPMNullAssertionID)
            try HostQuery.assertion(reason).check(unsafe IOPMAssertionCreateWithProperties(properties as CFDictionary, &created))
            id = created
        }

        deinit { _ = IOPMAssertionRelease(id) }
    }

    public enum Acknowledgment: Equatable, Sendable {
        case automatic
        case manual
    }

    public final class PowerChange: Sendable {
        public enum Message: Equatable, Hashable, Sendable {
            case canSleep
            case willNotSleep
            case willSleep
            case willPowerOn
            case hasPoweredOn

            fileprivate init(_ native: io_system_power_message) {
                self =
                    switch native {
                    case .can_sleep: .canSleep
                    case .will_not_sleep: .willNotSleep
                    case .will_sleep: .willSleep
                    case .will_power_on: .willPowerOn
                    case .has_powered_on: .hasPoweredOn
                    }
            }
        }

        public let message: Message
        private let reply: Mutex<(answers: [HostQuery: @Sendable () -> IOReturn], sent: HostQuery?)>

        init(message: Message, answers: [HostQuery: @Sendable () -> IOReturn]) {
            self.message = message
            reply = Mutex((answers, answers.isEmpty ? .allowPowerChange : nil))
        }

        deinit { _ = Result { () throws(HostError) in try allow() } }

        public func allow() throws(HostError) { try answer(.allowPowerChange) }

        public func vetoIdleSleep() throws(HostError) { try answer(.cancelPowerChange) }

        private func answer(_ answer: HostQuery) throws(HostError) {
            try reply.withLock { reply throws(HostError) in
                switch (reply.sent, reply.answers[answer]) {
                case (answer?, _): ()
                case (nil, let send?):
                    try answer.check(send())
                    reply = ([:], answer)
                case (nil, nil), (_?, _): throw .unsupported(answer)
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
            let reason = try Sysctl("kern.wakereason").string()
            return reason.isEmpty ? nil : reason
        } catch .system(_, .noSuchFileOrDirectory) { return nil }
    }

    private static func time(of name: String) throws(HostError) -> Date? {
        let time = try Sysctl(name).value(as: timeval.self)
        return time.tv_sec == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / TimeInterval(USEC_PER_SEC))
    }

    public static func request() throws(HostError) {
        let connection = IOPMFindPowerManagement(kIOMainPortDefault)
        switch connection {
        case IO_OBJECT_NULL: throw .absent(.powerManagement)
        default:
            defer { _ = IOServiceClose(connection) }
            try HostQuery.sleepSystem.check(IOPMSleepSystem(connection))
        }
    }

    public static func powerChanges(
        acknowledgment: Acknowledgment = .automatic, bufferingPolicy: AsyncStream<PowerChange>.Continuation.BufferingPolicy = .bufferingNewest(16)
    ) throws(HostError) -> AsyncStream<PowerChange> {
        let root = RootDomain()
        return try powerChanges(
            acknowledgment: acknowledgment, bufferingPolicy: bufferingPolicy, answers: { id in [.allowPowerChange: { root.allowChange(id) }, .cancelPowerChange: { root.cancelChange(id) }] },
            register: { receive throws(HostError) in try PowerRegistration(root, receive: receive).end })
    }

    static func powerChanges(
        acknowledgment: Acknowledgment, bufferingPolicy: AsyncStream<PowerChange>.Continuation.BufferingPolicy, answers: @escaping @Sendable (Int) -> [HostQuery: @Sendable () -> IOReturn],
        register: (@escaping @Sendable (PowerChange.Message, Int) -> Void) throws(HostError) -> @Sendable () -> Void
    ) throws(HostError) -> AsyncStream<PowerChange> {
        let (changes, continuation) = AsyncStream<PowerChange>.makeStream(bufferingPolicy: bufferingPolicy)
        let stop = try register { message, id in
            let awaited: Set<HostQuery> =
                switch (message, acknowledgment) {
                case (.canSleep, .manual): [.allowPowerChange, .cancelPowerChange]
                case (.canSleep, .automatic), (.willSleep, _): [.allowPowerChange]
                case (.willNotSleep, _), (.willPowerOn, _), (.hasPoweredOn, _): []
                }
            let change = PowerChange(message: message, answers: answers(id).filter { answer in awaited.contains(answer.key) })
            switch acknowledgment {
            case .automatic: _ = Result { () throws(HostError) in try change.allow() }
            case .manual: ()
            }
            continuation.yield(change)
        }
        continuation.onTermination = { _ in stop() }
        return changes
    }

    // --- [ASSERTIONS]

    public static func assertions() throws(HostError) -> Set<Assertion.Kind> {
        let levels: [String: Int] = try unsafe table(.assertionsStatus, IOPMCopyAssertionsStatus)
        return Set(levels.lazy.filter { _, level in level != kIOPMAssertionLevelOff }.map { name, _ in Assertion.Kind(rawValue: name) })
    }

    public static func assertions(of process: ProcessInstance) throws(HostError) -> [Assertion.Kind: [String]] {
        try process.read(exited: HostError.system(.process(process.pid), .noSuchProcess)) { () throws(HostError) in
            let holders: [NSNumber: [[String: Any]]] = try unsafe table(.assertionsByProcess, IOPMCopyAssertionsByProcess)
            let held = try (holders[NSNumber(value: process.pid)] ?? []).map { assertion throws(HostError) -> (kind: Assertion.Kind, reason: String, level: Int) in
                func field<Value>(_ key: String) throws(HostError) -> Value { try HostQuery.assertionsByProcess.decode(assertion[key]) }
                return try (Assertion.Kind(rawValue: field(kIOPMAssertionTypeKey)), field(kIOPMAssertionNameKey), field(kIOPMAssertionLevelKey))
            }
            return Dictionary(grouping: held.lazy.filter { assertion in assertion.level == kIOPMAssertionLevelOn }, by: \.kind).mapValues { assertions in Set(assertions.lazy.map(\.reason)).sorted() }
        }
    }

    private static func table<Table>(_ query: HostQuery, _ read: (UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn) throws(HostError) -> Table {
        var output: Unmanaged<CFDictionary>?
        let status = unsafe read(&output)
        let table = unsafe output?.takeRetainedValue()
        try query.check(status)
        return try query.decode(table)
    }
}

private final class RootDomain: Sendable {
    private let connection = Mutex<io_connect_t>(IO_OBJECT_NULL)

    func open(_ port: io_connect_t) throws(HostError) {
        switch port {
        case IO_OBJECT_NULL: throw .absent(.systemPowerRegistration)
        default: connection.withLock { connection in connection = port }
        }
    }

    deinit {
        switch connection.withLock(\.self) {
        case IO_OBJECT_NULL: ()
        case let port: _ = IOServiceClose(port)
        }
    }

    func allowChange(_ id: Int) -> IOReturn { IOAllowPowerChange(connection.withLock(\.self), id) }

    func cancelChange(_ id: Int) -> IOReturn { IOCancelPowerChange(connection.withLock(\.self), id) }
}

@safe private final class PowerRegistration: Sendable {
    private static let handlers = CallbackRegistry<@Sendable (SystemSleep.PowerChange.Message, Int) -> Void>()

    private let queue = DispatchQueue(label: String(reflecting: SystemSleep.PowerChange.self))
    private let handler: CallbackRegistry<@Sendable (SystemSleep.PowerChange.Message, Int) -> Void>.Registration
    private let root: RootDomain
    private let port: Mutex<IONotificationPortRef>
    private let notifier: io_object_t

    init(_ root: RootDomain, receive: @escaping @Sendable (SystemSleep.PowerChange.Message, Int) -> Void) throws(HostError) {
        self.root = root
        handler = Self.handlers.register(receive)
        var registered: IONotificationPortRef?
        var notifier: io_object_t = IO_OBJECT_NULL
        let connection = unsafe IORegisterForSystemPower(
            handler.context, &registered,
            { context, _, message, argument in
                switch (unsafe PowerRegistration.handlers[context], io_system_power_message(rawValue: message).map(SystemSleep.PowerChange.Message.init)) {
                case (let receive?, let message?): receive(message, Int(bitPattern: argument))
                case (nil, _), (_, nil): ()
                }
            }, &notifier)
        try root.open(connection)
        self.notifier = notifier
        unsafe port = Mutex(try HostQuery.systemPowerRegistration.require(registered))
        unsafe port.withLock { port in unsafe IONotificationPortSetDispatchQueue(port, queue) }
    }

    func end() {
        queue.async { [self] in
            var notifier = notifier
            _ = unsafe IODeregisterForSystemPower(&notifier)
            unsafe port.withLock { port in unsafe IONotificationPortDestroy(port) }
        }
    }
}
