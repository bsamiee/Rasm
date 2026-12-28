internal import BenchmarkSupport
internal import Concurrency
internal import Files
internal import Foundation
internal import JSONRPC

// --- [INPUTS] --------------------------------------------------------------------------

private struct Addition: Codable, Sendable {
    let left: Int
    let right: Int
}

private enum Call: Decodable, Sendable { case add(Addition) }

private let add = RemoteMethod<Addition, Int>("add")

@Sendable private func answer(_ call: Call) -> Server.Response {
    switch call {
    case .add(let addition): .value(addition.left + addition.right)
    }
}

private struct Socket: Sendable {
    let requests: [Addition]
    let connection: Connection<JSONRPCError>
    private let lifetime: Task<Result<Void, any Error>, Never>

    init(concurrent count: Int) async throws(any Error) {
        let opened = Deferred<Connection<JSONRPCError>, any Error>()
        let lifetime = Task {
            let result = await Result { () async throws(any Error) in
                try await URL(filePath: "/tmp", directoryHint: .isDirectory).withTemporaryDirectory { directory async throws(any Error) in
                    let transport = Transport.socket(directory.appending(component: "rpc.sock"))
                    let ready = Deferred<Void, Never>()
                    let server = Server(on: transport, onReady: { ready.resolve() }, answer)
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await server.run() }
                        group.addTask {
                            try await ready.value()
                            let connection = Connection<JSONRPCError>(to: transport)
                            opened.resolve(connection)
                            try await connection.run()
                        }
                        _ = try await group.next()
                        group.cancelAll()
                        try await group.waitForAll()
                    }
                }
            }
            opened.resolve(with: result.flatMap { _ in .failure(JSONRPCError.closed) })
            return result
        }
        do {
            connection = try await (opened.outcome() ?? .failure(CancellationError())).get()
            _ = try await connection.processIdentifier
        } catch {
            lifetime.cancel()
            _ = await lifetime.value
            throw error
        }
        self.lifetime = lifetime
        requests = (0..<count).map { left in Addition(left: left, right: 1_000) }
    }

    func close() async throws(any Error) {
        connection.close()
        lifetime.cancel()
        try await lifetime.value.get()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [1, 16].forEach { count in
        BenchmarkCase("broadcast-messages", "drained", count, "readers", moves: [.counted, .timed]) { _ in
            Array(0..<1_024)
        } run: { messages in
            let broadcast = Broadcast<Int>()
            let streams = (0..<count).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(messages.count)) }
            async let sums = streams.concurrentMap(maxConcurrent: count) { stream in await stream.reduce(0) { sum, message in sum + message } }
            messages.forEach(broadcast.yield)
            broadcast.finish()
            return await sums
        } check: { messages, sums in
            sums == Array(repeating: messages.count * (messages.count - 1) / 2, count: count)
        }.register()
    }
    [1, 64].forEach { count in
        BenchmarkCase("answer-requests", "socket", count, "concurrent", moves: [.timed]) { count in
            try await Socket(concurrent: count)
        } run: { socket in
            try await socket.requests.concurrentMap(maxConcurrent: socket.requests.count) { request async throws(JSONRPCError) in try await socket.connection.request(add, request) }
        } check: { socket, sums in
            socket.requests.elementsEqual(sums) { request, sum in request.left + request.right == sum }
        }.register { socket in try await socket.close() }
    }
}
