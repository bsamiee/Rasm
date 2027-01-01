internal import CDarwin.IOMessage
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import HamvarKeyboardProtocol
internal import Host
internal import InputMapping
internal import Logging
internal import Security
internal import ServiceLifecycle
internal import SystemConfiguration
internal import UnixSignals

// --- [TYPES] ---------------------------------------------------------------------------

public enum KeyboardService: Sendable {
    @DomainError fileprivate enum Failure {
        case identity
        case console
    }

    private enum Console: Equatable, Sendable {
        case login
        case user(uid_t)
        case unavailable

        static var current: Self {
            var id = uid_t.max
            switch unsafe SCDynamicStoreCopyConsoleUser(nil, &id, nil) {
            case .some where id == 0: return .login
            case .some where id != .max: return .user(id)
            case .some: return .unavailable
            case nil:
                let keys = [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray
                let snapshot = SCDynamicStoreCopyMultiple(nil, keys, nil)
                return snapshot.map { CFDictionaryGetCount($0) == 0 ? .login : .unavailable } ?? .unavailable
            }
        }
    }

    private enum Event: Sendable {
        case connected(UUID, uid_t, KeyboardChannel<KeyboardReply>)
        case request(UUID, KeyboardRequest)
        case disconnected(UUID, (any Error)?)
        case stopped(UUID)
        case console
        case power(SystemSleep.PowerChange)
    }

    private final class Listener: NSObject, NSXPCListenerDelegate, Sendable {
        static let changes = CallbackRegistry<@Sendable () -> Void>()
        let events = AsyncStream<Event>.makeStream()

        func listener(_: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            let uid = connection.effectiveUserIdentifier
            switch Console.current {
            case .user(uid):
                let (epoch, queue) = (UUID(), events.continuation)
                let channel = KeyboardChannel<KeyboardReply>(connection) { (request: KeyboardRequest) in
                    queue.yield(.request(epoch, request))
                } ended: { error in
                    queue.yield(.disconnected(epoch, error))
                }
                queue.yield(.connected(epoch, uid, channel))
                connection.activate()
                return true
            default: return false
            }
        }
    }

    // --- [LIFETIME]

    public static func run() async throws(any Error) {
        let service = ClosureService { try await cancelWhenGracefulShutdown { try await listen() } }
        try await ServiceGroup(services: [service], gracefulShutdownSignals: [.sigint, .sigterm], logger: Logger(label: String(reflecting: Self.self))).run()
    }

    private static func listen() async throws(any Error) {
        let bundle = Bundle.main
        let directories = sequence(first: bundle.bundleURL.deletingLastPathComponent()) { url in url.pathComponents.count > 1 ? url.deletingLastPathComponent() : nil }
        let identifier = try Failure.require(bundle.bundleIdentifier, or: .identity)
        let owner = try Failure.require(directories.first { $0.pathExtension == "app" }.flatMap(Bundle.init(url:))?.bundleIdentifier, or: .identity)
        let task = try Failure.require(SecTaskCreateFromSelf(nil), or: .identity)
        let team = try Failure.require(SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil) as? String, or: .identity)
        let listener = NSXPCListener(machServiceName: identifier)
        let delegate = Listener()
        listener.delegate = delegate
        listener.setConnectionCodeSigningRequirement("anchor apple generic and identifier \"\(owner)\" and certificate leaf[subject.OU] = \"\(team)\"")
        let events = delegate.events
        let registration = Listener.changes.register { events.continuation.yield(.console) }
        var context = unsafe SCDynamicStoreContext(version: 0, info: registration.context, retain: nil, release: nil, copyDescription: nil)
        let console = unsafe SCDynamicStoreCreate(nil, identifier as CFString, { _, _, context in unsafe Listener.changes[context]?() }, &context)
        let store = try Failure.require(console, or: .console)
        try Failure.require(SCDynamicStoreSetNotificationKeys(store, [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray, nil), .console)
        try Failure.require(SCDynamicStoreSetDispatchQueue(store, DispatchQueue(label: identifier)), .console)
        defer {
            listener.invalidate()
            registration.cancel()
            SCDynamicStoreSetDispatchQueue(store, nil)
            events.continuation.finish()
            extendLifetime(delegate)
        }
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .localDomainMask, appropriateFor: nil, create: true)
        let session = Session(owner: owner, defaults: JSONFile(root.appending(components: identifier, "keyboard.json")), queue: events.continuation)
        let power = try SystemSleep.powerChanges(acknowledgment: .manual, bufferingPolicy: .unbounded)
        events.continuation.yield(.console)
        listener.activate()
        await withDiscardingTaskGroup { group in
            group.addTask {
                await power.forEach { change in
                    switch change.message {
                    case .canSleep: acknowledge(change)
                    case .willSleep, .willNotSleep, .hasPoweredOn: events.continuation.yield(.power(change))
                    default: break
                    }
                }
            }
            await events.stream.prefix { _ in !Task.isCancelled }.forEach { await session.receive($0) }
            group.cancelAll()
        }
        await session.stop()
    }

    private static func acknowledge(_ change: SystemSleep.PowerChange) {
        do throws(HostError) { try change.allow() } catch { Logger(label: String(reflecting: Self.self)).error("Sleep acknowledgment failed") }
    }

    // --- [SESSION]

    private actor Session {
        let owner: String
        let defaults: JSONFile<KeyboardPlan>
        let queue: AsyncStream<Event>.Continuation
        let logger = Logger(label: String(reflecting: Session.self))
        private var peer: (id: UUID, uid: uid_t, channel: KeyboardChannel<KeyboardReply>)?
        private var sleeping = false
        private var running: (id: UUID, plan: KeyboardPlan, requests: AsyncStream<KeyboardRequest>.Continuation, task: Task<Void, Never>)?

        init(owner: String, defaults: JSONFile<KeyboardPlan>, queue: AsyncStream<Event>.Continuation) { (self.owner, self.defaults, self.queue) = (owner, defaults, queue) }

        func receive(_ event: Event) async {
            do {
                switch event {
                case .connected(let id, let uid, let channel):
                    switch Console.current {
                    case .user(uid) where !sleeping:
                        await reset()
                        switch Console.current {
                        case .user(uid):
                            peer = (id, uid, channel)
                            try channel.send(.ready)
                            logger.info("Keyboard session opened", metadata: ["peer": .string(owner), "uid": .stringConvertible(uid), "epoch": .stringConvertible(id)])
                        default: try channel.send(.revoked)
                        }
                    default: try channel.send(.revoked)
                    }
                case .disconnected(let id, let failure) where peer?.id == id:
                    switch failure {
                    case nil: peer = nil
                    case .some: logger.debug("Keyboard channel interrupted")
                    }
                    await reset()
                    try login()
                case .stopped(let id) where running?.id == id: await reset()
                case .console:
                    await reset()
                    try login()
                case .power(let change):
                    switch change.message {
                    case .willSleep:
                        sleeping = true
                        await reset()
                        acknowledge(change)
                    case .hasPoweredOn where sleeping, .willNotSleep where sleeping:
                        sleeping = false
                        try login()
                    default: break
                    }
                case .request(let id, let request) where peer?.id == id:
                    switch Console.current {
                    case .user(let uid) where uid == peer?.uid && !sleeping: try await handle(request)
                    default:
                        await reset()
                        try login()
                    }
                default: break
                }
            } catch is FileError {
                await stop()
                logger.error("Keyboard preferences unavailable")
                do { try peer?.channel.send(.failed(.preferences)) } catch { await reset() }
            } catch { await reset() }
        }

        private func login() throws(FileError) {
            switch Console.current {
            case .login where !sleeping:
                switch try defaults.read()?.login {
                case let plan? where Console.current == .login: start(plan, context: InputContext(), recording: nil)
                default: break
                }
            default: break
            }
        }

        private func handle(_ request: KeyboardRequest) async throws(any Error) {
            switch request {
            case .configure(let next, let context, _, let recording):
                switch next.login {
                case let copy? where copy != running?.plan.login: try defaults.write(copy)
                case nil where running == nil || running?.plan.beforeLogin == true: try defaults.remove()
                default: break
                }
                switch running {
                case nil: start(next, context: context, recording: recording)
                case .some:
                    running?.plan = next
                    running?.requests.yield(request)
                }
            case .pause: await stop()
            case .disable:
                await stop()
                try defaults.remove()
                try peer?.channel.send(.disabled)
            default: running?.requests.yield(request)
            }
        }

        private func start(_ plan: KeyboardPlan, context: InputContext, recording: UUID?) {
            let id = UUID()
            let requests = AsyncStream<KeyboardRequest>.makeStream()
            let route = Remapping(plan: plan, channel: peer?.channel, context: context, recording: recording)
            running = (
                id, plan, requests.continuation,
                Task { [queue] in
                    await route.run(requests.stream)
                    queue.yield(.stopped(id))
                }
            )
        }

        private func reset() async {
            let prior = peer.take()
            await stop()
            do throws(KeyboardChannel<KeyboardReply>.Failure) { try prior?.channel.send(.revoked) } catch { logger.debug("Keyboard link ended") }
        }

        func stop() async {
            let prior = running.take()
            prior?.task.cancel()
            prior?.requests.finish()
            await prior?.task.value
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardPlan {
    fileprivate var login: Self? {
        let rules = (beforeLogin ? snapshot.rules : []).compactMap { group -> InputRule<KeyboardOutput>? in
            let rows = group.rows.filter { row in
                row.enabled && row.trigger.isKeyboardInput && row.condition.availableBeforeLogin
                    && row.outputs.allSatisfy { output in
                        switch output.action {
                        case .key, .modifiers, .sticky: output.condition.availableBeforeLogin
                        default: false
                        }
                    }
            }
            return group.enabled && group.condition.availableBeforeLogin && !rows.isEmpty ? InputRule(id: group.id, name: "", condition: group.condition, rows: rows) : nil
        }
        let keys = Set(rules.lazy.flatMap(\.rows).flatMap(\.outputs).compactMap(\.action.trigger))
        return rules.isEmpty
            ? nil
            : Self(
                snapshot: RuleSnapshot(rules: rules, timing: snapshot.timing), forwarded: [], outputKeys: keys, layout: layout, keyboards: [], allowsSessionInput: false, beforeLogin: true,
                cancelWindow: .zero, acquisitionTimeout: acquisitionTimeout, serviceDelays: serviceDelays, capacity: capacity)
    }
}

extension InputCondition { fileprivate var availableBeforeLogin: Bool { leaves.allSatisfy { $0 == .changed } } }
