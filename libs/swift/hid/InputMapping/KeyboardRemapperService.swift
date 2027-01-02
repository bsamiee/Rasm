internal import CDarwin.IOMessage
internal import Concurrency
internal import Darwin
internal import Dispatch
public import Encoding
internal import Files
public import Foundation
internal import Host
internal import Logging
internal import MemberwiseInit
internal import SystemConfiguration

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol RemapperMessages: NSObjectProtocol, Sendable { func deliver(_ message: Data) }

private final class Receiver: NSObject, RemapperMessages {
    let receive: @Sendable (Data) -> Void

    init(_ receive: @escaping @Sendable (Data) -> Void) { self.receive = receive }

    func deliver(_ message: Data) { receive(message) }
}

private final class Channel<Message: Encodable & Sendable>: Sendable {
    private let peer: (any RemapperMessages)?

    init<Incoming: Decodable & Sendable>(_ connection: NSXPCConnection, receive: @escaping @Sendable (Incoming) -> Void, ended: @escaping @Sendable (KeyboardRemapper.LinkError) -> Void) {
        let face = NSXPCInterface(with: (any RemapperMessages).self)
        connection.remoteObjectInterface = face
        connection.exportedInterface = face
        connection.exportedObject = Receiver { data in do { receive(try PropertyListDecoder().decode(Incoming.self, from: data)) } catch { ended(.undecodable(error)) } }
        connection.invalidationHandler = { ended(.invalidated) }
        connection.interruptionHandler = { ended(.interrupted) }
        peer = connection.remoteObjectProxyWithErrorHandler { ended(.refused($0)) } as? any RemapperMessages
    }

    func send(_ message: Message) throws(KeyboardRemapper.LinkError) {
        switch peer {
        case let peer?: do { peer.deliver(try PropertyListEncoder().encode(message)) } catch { throw .unencodable(error) }
        case nil: throw .invalidated
        }
    }
}

extension KeyboardRemapper {
    public enum LinkError: Error, Sendable {
        case invalidated
        case interrupted
        case refused(any Error)
        case undecodable(any Error)
        case unencodable(any Error)
        case overflow
    }

    @DomainError public enum ServiceError { case consoleUnobservable }

    final class Connection {
        let replies: AsyncThrowingStream<Reply, any Error>
        private let connection: NSXPCConnection
        private let channel: Channel<Request>

        init(machService: String, serverRequirement: String, capacity: Int) {
            let (stream, sink) = AsyncThrowingStream<Reply, any Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
            let connection = NSXPCConnection(machServiceName: machService, options: .privileged)
            connection.setCodeSigningRequirement(serverRequirement)
            channel = Channel(connection) { (reply: Reply) in
                switch sink.yield(reply) {
                case .dropped: sink.finish(throwing: LinkError.overflow)
                default: return
                }
            } ended: { failure in
                switch failure {
                case .invalidated: sink.finish()
                default: sink.finish(throwing: failure)
                }
            }
            (replies, self.connection) = (stream, connection)
            connection.activate()
        }

        func send(_ request: Request) throws(LinkError) { try channel.send(request) }
        func invalidate() { connection.invalidate() }
    }

    @MemberwiseInit(.public) public struct Service: Sendable {
        fileprivate enum Console: Equatable, Sendable {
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

        fileprivate enum Event: Sendable {
            case connected(UUID, uid_t, Channel<Reply>)
            case request(UUID, Request)
            case disconnected(UUID)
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
                    let channel = Channel<Reply>(connection) { (request: Request) in
                        queue.yield(.request(epoch, request))
                    } ended: { _ in
                        queue.yield(.disconnected(epoch))
                    }
                    queue.yield(.connected(epoch, uid, channel))
                    connection.activate()
                    return true
                default: return false
                }
            }
        }

        public let machService: String
        public let peerRequirement: String
        public let storage: URL
        public let build: String

        public func run() async throws(any Error) {
            let listener = NSXPCListener(machServiceName: machService)
            let delegate = Listener()
            listener.delegate = delegate
            listener.setConnectionCodeSigningRequirement(peerRequirement)
            let events = delegate.events
            let registration = Listener.changes.register { events.continuation.yield(.console) }
            var context = unsafe SCDynamicStoreContext(version: 0, info: registration.context, retain: nil, release: nil, copyDescription: nil)
            let console = unsafe SCDynamicStoreCreate(nil, machService as CFString, { _, _, context in unsafe Listener.changes[context]?() }, &context)
            let store = try ServiceError.require(console, or: .consoleUnobservable)
            try ServiceError.require(SCDynamicStoreSetNotificationKeys(store, [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray, nil), .consoleUnobservable)
            try ServiceError.require(SCDynamicStoreSetDispatchQueue(store, DispatchQueue(label: machService)), .consoleUnobservable)
            defer {
                listener.invalidate()
                registration.cancel()
                SCDynamicStoreSetDispatchQueue(store, nil)
                events.continuation.finish()
                extendLifetime(delegate)
            }
            let session = Coordinator(plans: CodableFile(storage), queue: events.continuation, build: build)
            let power = try SystemSleep.powerChanges(acknowledgment: .manual, bufferingPolicy: .unbounded)
            events.continuation.yield(.console)
            listener.activate()
            await withDiscardingTaskGroup { group in
                group.addTask {
                    await power.forEach { change in
                        switch change.message {
                        case .canSleep: await session.acknowledge(change)
                        case .willSleep, .willNotSleep, .hasPoweredOn: events.continuation.yield(.power(change))
                        default: return
                        }
                    }
                }
                await events.stream.prefix { _ in !Task.isCancelled }.forEach { await session.receive($0) }
                group.cancelAll()
            }
            await session.stop()
        }
    }

    // --- [SESSION]

    fileprivate actor Coordinator {
        private let plans: CodableFile<Plan>
        private let queue: AsyncStream<Service.Event>.Continuation
        private var peer: (id: UUID, uid: uid_t, channel: Channel<Reply>)?
        private var isSleeping = false
        private var running: (id: UUID, plan: Plan, requests: AsyncStream<Request>.Continuation, task: Task<Void, Never>)?

        private var console = Service.Console.unavailable
        private let build: String
        private let logger = Logger(label: String(reflecting: Service.self))

        init(plans: CodableFile<Plan>, queue: AsyncStream<Service.Event>.Continuation, build: String) { (self.plans, self.queue, self.build) = (plans, queue, build) }

        func acknowledge(_ change: SystemSleep.PowerChange) { do throws(HostError) { try change.allow() } catch { send(.failed(.power)) } }

        func receive(_ event: Service.Event) async {
            let current = Service.Console.current
            do {
                switch event {
                case .connected(let id, let uid, let channel) where peer == nil && current == .user(uid) && !isSleeping:
                    await stop()
                    console = current
                    peer = (id, uid, channel)
                    send(.ready(build: build))
                case .connected(_, _, let channel): do throws(LinkError) { try channel.send(.revoked) } catch { logger.debug("Connection ended before refusal") }
                case .disconnected(let id) where peer?.id == id:
                    peer = nil
                    await stop()
                    try startUnattended(on: current)
                case .stopped(let id) where running?.id == id: await reset()
                case .console where console != current:
                    console = current
                    await reset()
                    try startUnattended(on: current)
                case .power(let change) where change.message == .willSleep:
                    isSleeping = true
                    await reset()
                    acknowledge(change)
                case .power where isSleeping:
                    isSleeping = false
                    console = current
                    try startUnattended(on: current)
                case .request(let id, let request) where peer?.id == id && current == console && !isSleeping: try await handle(request)
                case .request(let id, _) where peer?.id == id:
                    console = current
                    await reset()
                    try startUnattended(on: current)
                default: return
                }
            } catch {
                logger.error("Login plan storage failed", metadata: ["reason": "\(error)"])
                send(.failed(.storage))
            }
        }

        private func startUnattended(on console: Service.Console) throws(FileError) {
            switch try (console == .login && !isSleeping ? plans.read()?.unattended : nil) {
            case let plan?: start(plan, context: RuleContext(), recording: nil)
            case nil: return
            }
        }

        private func publish(_ candidate: Plan?) throws(FileError) {
            switch candidate?.unattended {
            case let next?:
                let previous = Result { () throws(FileError) in try plans.read() }
                switch previous {
                case .success(next?): return
                default: try plans.write(next)
                }
            case nil: try plans.url.remove()
            }
        }

        private func handle(_ request: Request) async throws(FileError) {
            switch request {
            case .publish(let plan): try publish(plan)
            case .configure(let next, let context, _, let recording) where running == nil || next.needsPointer && running?.plan.needsPointer == false:
                await stop()
                start(next, context: context, recording: recording)
            case .configure(let next, _, _, _):
                running?.plan = next
                running?.requests.yield(request)
            case .pause:
                await stop()
                send(.paused)
            case .disable:
                await stop()
                try publish(nil)
                send(.disabled)
            default: running?.requests.yield(request)
            }
        }

        private func start(_ plan: Plan, context: RuleContext, recording: UUID?) {
            let id = UUID()
            let requests = AsyncStream<Request>.makeStream()
            let remapper = KeyboardRemapper(plan, context: context, recording: recording)
            let link = peer
            running = (
                id, plan, requests.continuation,
                Task { [queue] in
                    await remapper.run(requests.stream) { reply in do throws(LinkError) { try link?.channel.send(reply) } catch { queue.yield(.disconnected(link?.id ?? id)) } }
                    queue.yield(.stopped(id))
                }
            )
        }

        private func send(_ reply: Reply) {
            switch peer {
            case nil: return
            case let client?: do throws(LinkError) { try client.channel.send(reply) } catch { queue.yield(.disconnected(client.id)) }
            }
        }

        private func reset() async {
            let prior = peer.take()
            await stop()
            do throws(LinkError) { try prior?.channel.send(.revoked) } catch { return }
        }

        func stop() async {
            let prior = running.take()
            prior?.task.cancel()
            prior?.requests.finish()
            await prior?.task.value
        }
    }
}
