public import CDarwin.IOMessage
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
private import MemberwiseInit
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSleep: Equatable, Sendable {
    public struct ScheduledEvent: Hashable, Sendable {
        @MemberwiseInit(.public) public struct Kind: RawRepresentable, Hashable, Sendable {
            public static let wake = Self(rawValue: kIOPMAutoWake)
            public static let powerOn = Self(rawValue: kIOPMAutoPowerOn)
            public static let wakeOrPowerOn = Self(rawValue: kIOPMAutoWakeOrPowerOn)
            public static let sleep = Self(rawValue: kIOPMAutoSleep)
            public static let shutdown = Self(rawValue: kIOPMAutoShutdown)
            public static let restart = Self(rawValue: kIOPMAutoRestart)

            public let rawValue: String
        }

        public let time: Date
        public let kind: Kind
        public let scheduledBy: String?
        public let processID: pid_t?

        init(_ properties: [String: Any]) throws(HostError) {
            let query = HostQuery.powerManagement
            time = try query.decode(properties[kIOPMPowerEventTimeKey])
            kind = try Kind(rawValue: query.decode(properties[kIOPMPowerEventTypeKey]))
            scheduledBy = try properties[kIOPMPowerEventAppNameKey].map(query.decode)
            processID = try properties[kIOPMPowerEventAppPIDKey].map(query.decode)
        }
    }

    public enum Acknowledgment: Equatable, Sendable {
        case automatic
        case manual
    }

    public final class PowerChange: Sendable {
        enum Answer: Hashable, Sendable {
            case allow
            case veto
        }

        private enum Reply: Sendable {
            case pending(@Sendable (Answer) -> IOReturn)
            case sent(Answer, @Sendable () -> IOReturn)

            var outstanding: (@Sendable (Answer) -> IOReturn)? {
                switch self {
                case .pending(let send): send
                case .sent: nil
                }
            }
        }

        public let message: SystemPowerMessage
        private let reply: Mutex<Reply>

        init(message: SystemPowerMessage, acknowledgment: Acknowledgment = .manual, send: @escaping @Sendable (Answer) -> IOReturn) {
            self.message = message
            let initial: Reply =
                switch (message, acknowledgment) {
                case (.canSleep, .manual), (.willSleep, .manual): .pending(send)
                case (.canSleep, .automatic), (.willSleep, .automatic): .sent(.allow, { [status = send(.allow)] in status })
                case (.willNotSleep, _), (.willPowerOn, _), (.hasPoweredOn, _): .sent(.allow, { kIOReturnSuccess })
                }
            reply = Mutex(initial)
        }

        deinit { _ = reply.withLock(\.outstanding)?(.allow) }

        public func allow() throws(HostError) { try answer(.allow) }
        public func vetoIdleSleep() throws(HostError) { try answer(.veto) }

        private func answer(_ answer: Answer) throws(HostError) {
            let perform = try reply.withLock { reply throws(HostError) -> @Sendable () -> IOReturn in
                switch reply {
                case .pending(let send) where answer == .allow || message == .canSleep:
                    let result = Deferred<IOReturn, Never>()
                    reply = .sent(answer, { result.wait().get() })
                    return {
                        let status = send(answer)
                        result.resolve(status)
                        return status
                    }
                case .sent(answer, let status): return status
                case .pending, .sent: throw .unsupported(.powerManagement)
                }
            }
            try HostQuery.powerManagement.check(perform())
        }
    }

    @safe struct Calls: Sendable {
        var open: @Sendable (UnsafeMutableRawPointer?) -> (connection: io_connect_t, port: UInt, notifier: io_object_t) = { context in
            var port: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let connection = unsafe IORegisterForSystemPower(
                context, &port, { context, _, message, argument in unsafe SystemSleep.receive(message, Int(bitPattern: argument), in: context) }, &notifier)
            return (connection, UInt(bitPattern: port), notifier)
        }

        var schedule: @Sendable (UInt, DispatchQueue) -> Void = { port, queue in unsafe IONotificationPortSetDispatchQueue(OpaquePointer(bitPattern: port), queue) }

        var answer: @Sendable (io_connect_t, PowerChange.Answer, Int) -> IOReturn = { connection, answer, id in
            switch answer {
            case .allow: IOAllowPowerChange(connection, id)
            case .veto: IOCancelPowerChange(connection, id)
            }
        }

        var deregister: @Sendable (io_object_t) -> Void = { notifier in
            var notifier = notifier
            _ = unsafe IODeregisterForSystemPower(&notifier)
        }

        var destroy: @Sendable (UInt) -> Void = { port in unsafe IONotificationPortDestroy(OpaquePointer(bitPattern: port)) }
        var close: @Sendable (io_connect_t) -> Void = { connection in _ = IOServiceClose(connection) }

        func connect(_ context: UnsafeMutableRawPointer?) throws(HostError) -> (connection: io_connect_t, port: UInt, notifier: io_object_t) {
            let opened = unsafe open(context)
            try HostError.require(opened.connection != IO_OBJECT_NULL, .absent(.powerManagement))
            func failure() -> HostError {
                close(opened.connection)
                return .absent(.powerManagement)
            }
            let port = opened.port == 0 ? nil : opened.port
            let notifier = opened.notifier == IO_OBJECT_NULL ? nil : opened.notifier
            switch (port, notifier) {
            case (.some, .some): return opened
            case (let port?, nil):
                destroy(port)
                throw failure()
            case (nil, let notifier?):
                deregister(notifier)
                throw failure()
            case (nil, nil): throw failure()
            }
        }
    }

    private static let handlers = CallbackRegistry<@Sendable (SystemPowerMessage, Int) -> Void>()

    public let sleepTime: Date?
    public let wakeTime: Date?
    public let wakeReason: String?
}

extension SystemSleep {
    public init() throws(HostError) { try self.init(sleepTime: Self.time(of: "kern.sleeptime"), wakeTime: Self.time(of: "kern.waketime"), wakeReason: Self.readWakeReason()) }

    public static var supportsFullSleep: Bool { IOPMSleepEnabled() != 0 }

    public static func scheduledEvents() throws(HostError) -> [ScheduledEvent] {
        let schedule = unsafe IOPMCopyScheduledPowerEvents()?.takeRetainedValue()
        let events: [[String: Any]] = try schedule.map(HostQuery.powerManagement.decode) ?? []
        return try events.map(ScheduledEvent.init)
    }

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

    // --- [REQUESTS]

    public static func request() throws(HostError) { try request(connect: { IOPMFindPowerManagement(kIOMainPortDefault) }, sleep: IOPMSleepSystem, close: IOServiceClose) }

    static func request(connect: () -> io_connect_t, sleep: (io_connect_t) -> IOReturn, close: (io_connect_t) -> IOReturn) throws(HostError) {
        let query = HostQuery.powerManagement
        let connection = connect()
        try HostError.require(connection != IO_OBJECT_NULL, .absent(query))
        try HostError.withCleanup { () throws(HostError) in
            try query.check(sleep(connection))
        } cleanup: { () throws(HostError) in
            try query.check(close(connection))
        }
    }

    // --- [OBSERVATION]

    public static func powerChanges(
        acknowledgment: Acknowledgment = .automatic, bufferingPolicy: AsyncStream<PowerChange>.Continuation.BufferingPolicy = .bufferingNewest(16)
    ) throws(HostError) -> AsyncStream<PowerChange> { try powerChanges(acknowledgment: acknowledgment, bufferingPolicy: bufferingPolicy, through: Calls()) }

    static func powerChanges(acknowledgment: Acknowledgment, bufferingPolicy: AsyncStream<PowerChange>.Continuation.BufferingPolicy, through calls: Calls) throws(HostError) -> AsyncStream<PowerChange>
    {
        try AsyncStream(
            bufferingPolicy: bufferingPolicy,
            observing: { continuation throws(HostError) -> CollectionOfOne<Registration> in
                let delivery = Mutex<(@Sendable (SystemPowerMessage, Int) -> Void)?>(nil)
                let handler = handlers.register { message, id in delivery.withLock(\.self)?(message, id) }
                let opened = try unsafe calls.connect(handler.context)
                let root = Registration { calls.close(opened.connection) }
                let deliver: @Sendable (SystemPowerMessage, Int) -> Void = { message, id in
                    let change = PowerChange(message: message, acknowledgment: acknowledgment) { answer in
                        defer { extendLifetime(root) }
                        return calls.answer(opened.connection, answer, id)
                    }
                    continuation.yield(change)
                }
                delivery.withLock { $0 = deliver }
                let queue = DispatchSerialQueue(label: String(reflecting: PowerChange.self))
                calls.schedule(opened.port, queue)
                return CollectionOfOne(
                    Registration {
                        queue.async {
                            handler.cancel()
                            calls.deregister(opened.notifier)
                            calls.destroy(opened.port)
                            extendLifetime(root)
                        }
                    })
            })
    }

    static func receive(_ message: UInt32, _ id: Int, in context: UnsafeMutableRawPointer?) {
        switch SystemPowerMessage(rawValue: message) {
        case let event?: unsafe handlers[context]?(event, id)
        case nil: return
        }
    }
}
