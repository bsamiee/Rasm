internal import Concurrency
internal import CoreFoundation
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import MacOSSPI
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

actor MobileService {
    enum Kind: String, Sendable {
        case companions = "com.apple.companion_proxy"
        case heartbeat = "com.apple.mobile.heartbeat"
    }

    private enum Command: String, Sendable {
        case registry = "GetDeviceRegistry"
        case ping = "Marco"
        case pong = "Polo"

        static let key = "Command"
    }

    private enum RegistryError: String, Sendable { case noPairedWatches = "NoPairedWatches" }

    private struct Socket: ~Copyable, Sendable {
        let owner: OwnedFileDescriptor
        var shutdown: Result<Void, Errno>?

        mutating func interrupt() {
            let descriptor = owner.descriptor
            shutdown = Result { () throws(Errno) in _ = try fileCall(retryingInterrupts: true) { Darwin.shutdown(descriptor.rawValue, SHUT_RDWR) } }
        }

        consuming func finish<Value>(_ result: Result<Value, HostError>, for query: HostQuery) throws(HostError) -> Value {
            let response: Result<Value, HostError> =
                switch (shutdown, result) {
                case (.success?, .failure(.mobile)), (.success?, .failure(.absent)): .failure(.cancelled)
                default: result
                }
            let interruption = shutdown?.failure.map { HostError.system(query, $0) }
            do throws(Errno) { try owner.close() } catch { return try response.joined(with: HostError([interruption, .system(query, error)])) }
            return try response.joined(with: interruption)
        }
    }

    private nonisolated let queue = DispatchSerialQueue(label: String(reflecting: MobileService.self), qos: .utility)
    private nonisolated let request: MobileRequest
    private var service: AMDServiceConnection?

    init(_ service: sending AMDServiceConnection, request: MobileRequest) {
        self.service = service
        self.request = request
    }

    isolated deinit { service?.invalidate() }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private func exchange<Value: Sendable>(_ body: (AMDServiceConnection) throws(HostError) -> Value) async throws(HostError) -> Value {
        let query = request.query
        let connection = try query.require(service.take())
        defer { connection.invalidate() }
        try request.admit()
        let socket = connection.socket
        try HostError.require(socket >= 0, .absent(query))
        let owner = try HostError.catching(FileDescriptor(rawValue: socket).duplicate(minimum: 0)) { .system(query, $0) }
        let interrupt = Mutex<Socket?>(Socket(owner: owner))
        let result = await withTaskCancellationHandler {
            Result { () throws(HostError) in try body(connection) }
        } onCancel: {
            interrupt.withLock { $0?.interrupt() }
        }
        let held = try query.require(interrupt.withLock { $0.take() })
        return try held.finish(result, for: query)
    }

    private func send(_ command: Command, to connection: AMDServiceConnection, format: CFPropertyListFormat) throws(HostError) {
        try request.admit()
        let message = [Command.key: command.rawValue] as CFDictionary
        try request.query.checkMobile(connection.send(message, format: format))
    }

    private func receive(from connection: AMDServiceConnection, format: inout CFPropertyListFormat) throws(HostError) -> [String: Any]? {
        try request.admit()
        var status: Int32 = KERN_SUCCESS
        let message = unsafe connection.receive(format: &format, status: &status)
        try request.query.checkMobile(status)
        return try message.map(request.query.decode)
    }

    func companionIdentifiers() async throws(HostError) -> [String] {
        try await exchange { connection throws(HostError) in
            var format = CFPropertyListFormat.binaryFormat_v1_0
            try send(.registry, to: connection, format: format)
            let reply = try request.query.require(receive(from: connection, format: &format))
            let issue = try reply["Error"].map { value throws(HostError) in OpenEnum<RegistryError>(rawValue: try request.query.decode(value)) }
            switch issue {
            case .known(.noPairedWatches): return []
            case .unknown(let reason): throw .unrecognized(request.query, reason)
            case nil: return try request.query.decode(reply["PairedDevicesArray"])
            }
        }
    }

    private func respond(ready: Deferred<Void, Never>) async throws(HostError) {
        try await exchange { connection throws(HostError) in
            var format = CFPropertyListFormat.binaryFormat_v1_0
            ready.resolve()
            while let reply = try receive(from: connection, format: &format) {
                let command: String = try request.query.decode(reply[Command.key])
                try HostError.require(Command(rawValue: command) == .ping, .unrecognized(request.query, command))
                try send(.pong, to: connection, format: format)
            }
            throw .absent(request.query)
        }
    }

    nonisolated func run<Value: Sendable>(during operation: @escaping @Sendable () async throws(HostError) -> Value) async throws(HostError) -> Value {
        let ready = Deferred<Void, Never>()
        return try await request.run { [request] () async throws(HostError) in
            _ = await ready.outcome()
            try request.admit()
            return try await operation()
        } monitoring: { [self] () async throws(HostError) in
            try await respond(ready: ready)
        }
    }
}
