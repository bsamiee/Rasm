internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

struct MobileRequest: Sendable {
    let connection: MobileConnection
    let query: HostQuery
    let deadline: ContinuousClock.Instant

    func admit() throws(HostError) {
        try HostError.checkCancellation()
        try HostError.require(.now < deadline, .timedOut(query))
        try HostError.require(!connection.detached.isResolved, .absent(query))
    }

    func perform<Value: Sendable>(_ operation: @escaping @Sendable (isolated MobileConnection) async throws(HostError) -> Value) async throws(HostError) -> Value {
        try admit()
        let reply = Deferred<Value, HostError>()
        let worker = Task {
            let result = await Result { () async throws(HostError) in try await operation(connection) }
            let delivered = reply.resolve(with: result)
            switch result {
            case .failure(.cancelled), .failure(.timedOut): break
            case .failure(.absent) where connection.detached.isResolved: break
            case .failure(let error) where !delivered: await MobileDiscovery.shared.value.report(error)
            default: break
            }
        }
        return try await withTaskCancellationHandler {
            await Task.withPriorityForwarded(to: worker) { await reply.wait() }
        } onCancel: {
            worker.cancel()
            reply.resolve(with: .failure(.cancelled))
        }.get()
    }

    @concurrent func run<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws(HostError) -> Value, monitoring monitor: @escaping @Sendable () async throws(HostError) -> Void
    ) async throws(HostError) -> Value {
        try admit()
        let (outcome, remaining) = await withTaskGroup(of: Result<Value, HostError>.self) { group in
            group.addTask { await Result(catching: operation) }
            group.addTask { .failure(await HostError.failure(of: monitor) ?? .cancelled) }
            let first = await group.next() ?? .failure(.cancelled)
            group.cancelAll()
            return (first, await group.next()?.failure)
        }
        let cleanup = HostError(remaining?.errors.filter { $0 != .cancelled } ?? [])
        switch HostError.failure(of: admit) {
        case nil: return try outcome.joined(with: cleanup)
        case let reason?:
            let errors = [outcome.failure, cleanup].compactMap(\.self).flatMap(\.errors)
            throw reason.adding(errors.filter { $0 != reason && $0 != .cancelled })
        }
    }

    func service(_ kind: MobileService.Kind) async throws(HostError) -> MobileService { try await perform { connection async throws(HostError) in try connection.service(kind, for: self) } }
}

actor MobileConnection {
    nonisolated let key: ObjectIdentifier
    nonisolated let detached = Deferred<Void, Never>()
    private nonisolated let queue = DispatchSerialQueue(label: String(reflecting: MobileConnection.self))
    private let device: AMDevice
    private var identity: MobileDevice.Identity?

    init(_ device: sending AMDevice, key: ObjectIdentifier) {
        self.device = device
        self.key = key
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    func identity(_ request: MobileRequest) throws(HostError) -> MobileDevice.Identity {
        switch identity {
        case let known? where known.deviceClass != nil: return known
        default:
            let current = try session(request) { () throws(HostError) in try MobileDevice.Identity(values(for: request.query), query: request.query) }
            identity = current
            return current
        }
    }

    func power(_ request: MobileRequest) throws(HostError) -> MobileDevice.Power {
        try session(request) { () throws(HostError) in try MobileDevice.Power(values(for: request.query, domain: "com.apple.mobile.battery"), query: request.query, observedAt: .now) }
    }

    private func values(for query: HostQuery, domain: String? = nil) throws(HostError) -> [String: Any] {
        var status: Int32 = KERN_SUCCESS
        let value = unsafe device.copyValue(domain: domain as CFString?, key: nil, status: &status)
        try query.checkMobile(status)
        return try query.decode(value)
    }

    func service(_ kind: MobileService.Kind, for request: MobileRequest) throws(HostError) -> MobileService {
        try HostError.require(AMDServiceConnection.isAvailable(), .unsupported(request.query))
        return try session(request) { () throws(HostError) in
            var status: Int32 = KERN_SUCCESS
            let opened = unsafe device.startService(kind.rawValue as CFString, options: nil, status: &status)
            try request.query.checkMobile(status)
            switch opened {
            case let service?: return MobileService(service, request: request)
            case nil: throw .absent(request.query)
            }
        }
    }

    private func session<Value: Sendable>(_ request: MobileRequest, _ operation: () throws(HostError) -> Value) throws(HostError) -> Value {
        let query = request.query
        try request.admit()
        try query.checkMobile(device.connect())
        return try HostError.withCleanup { () throws(HostError) in
            try request.admit()
            try query.checkMobile(device.validatePairing())
            try request.admit()
            try query.checkMobile(device.startSession())
            return try HostError.withCleanup { () throws(HostError) in
                try request.admit()
                return try operation()
            } cleanup: { () throws(HostError) in
                try query.checkMobile(device.stopSession())
            }
        } cleanup: { () throws(HostError) in
            try query.checkMobile(device.disconnect())
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostQuery { func checkMobile(_ status: Int32) throws(HostError) { try HostError.require(status == KERN_SUCCESS, .mobile(self, status)) } }

extension MobileDevice.Attachment {
    func read<Value: Sendable>(
        _ query: HostQuery, until deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable (MobileRequest) async throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        try HostError.require(.now < deadline, .timedOut(query))
        let request = try MobileRequest(connection: query.require(connection), query: query, deadline: deadline)
        return try await request.run { () async throws(HostError) in
            try await operation(request)
        } monitoring: { () async throws(HostError) in
            _ = await Task.withDeadline(at: deadline, clock: ContinuousClock()) { await request.connection.detached.outcome() }
            try request.admit()
        }
    }
}
