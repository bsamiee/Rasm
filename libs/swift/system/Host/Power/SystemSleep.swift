internal import CDarwin.IOMessage
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemSleep: Equatable, Sendable {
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

        enum Answer: Hashable, Sendable {
            case allow
            case veto
        }

        private enum Reply: Sendable {
            case pending(@Sendable (Answer) -> IOReturn)
            case sent(Answer, Result<Void, HostError>)
        }

        public let message: Message
        private let reply: Mutex<Reply>

        init(message: Message, send: @escaping @Sendable (Answer) -> IOReturn) {
            self.message = message
            reply = Mutex([.canSleep, .willSleep].contains(message) ? .pending(send) : .sent(.allow, .success(())))
        }

        deinit { _ = HostError.failure(of: allow) }

        public func allow() throws(HostError) { try answer(.allow) }
        public func vetoIdleSleep() throws(HostError) { try answer(.veto) }

        private func answer(_ answer: Answer) throws(HostError) {
            let (result, displaced) = reply.withLock { reply -> (Result<Void, HostError>, Reply) in
                let held = reply
                switch held {
                case .pending(let send) where answer == .allow || message == .canSleep:
                    let result = Result { () throws(HostError) in try HostQuery.powerManagement.check(send(answer)) }
                    reply = .sent(answer, result)
                    return (result, held)
                case .sent(answer, let result): return (result, held)
                case .pending, .sent: return (.failure(.unsupported(.powerManagement)), held)
                }
            }
            extendLifetime(displaced)
            try result.get()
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
    }

    private final class RootDomain: Sendable {
        private let connection = Mutex<io_connect_t>(IO_OBJECT_NULL)
        private let calls: Calls

        init(_ calls: Calls) { self.calls = calls }

        deinit {
            let held = connection.withLock(\.self)
            (held == IO_OBJECT_NULL ? nil : calls.close)?(held)
        }

        func adopt(_ opened: io_connect_t) { connection.withLock { connection in connection = opened } }

        func answer(_ answer: PowerChange.Answer, _ id: Int) -> IOReturn { calls.answer(connection.withLock(\.self), answer, id) }
    }

    private static let handlers = CallbackRegistry<@Sendable (PowerChange.Message, Int) -> Void>()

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
            observing: { continuation throws(HostError) -> [Registration] in
                let root = RootDomain(calls)
                let handler = handlers.register { message, id in
                    let change = PowerChange(message: message) { answer in root.answer(answer, id) }
                    _ = HostError.failure { () throws(HostError) in try (acknowledgment == .automatic ? change : nil)?.allow() }
                    continuation.yield(change)
                }
                let opened = unsafe calls.open(handler.context)
                try HostError.require(opened.connection != IO_OBJECT_NULL, .absent(.powerManagement))
                root.adopt(opened.connection)
                let queue = DispatchQueue(label: String(reflecting: PowerChange.self))
                calls.schedule(opened.port, queue)
                let registration = Registration {
                    queue.async {
                        handler.cancel()
                        calls.deregister(opened.notifier)
                        calls.destroy(opened.port)
                        extendLifetime(root)
                    }
                }
                return [registration]
            })
    }

    static func receive(_ message: UInt32, _ id: Int, in context: UnsafeMutableRawPointer?) {
        let handler = unsafe handlers[context]
        let deliver = io_system_power_message(rawValue: message).map { native in { handler?(PowerChange.Message(native), id) } }
        deliver?()
    }
}
