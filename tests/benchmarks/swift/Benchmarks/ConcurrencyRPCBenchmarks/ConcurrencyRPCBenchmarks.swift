internal import BenchmarkSupport
internal import Concurrency
internal import Files
internal import Foundation
internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Addition: Codable, Sendable {
    let left: Int
    let right: Int
}

private enum Call: Decodable, Sendable { case add(left: Int, right: Int) }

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
                    let client = Connection<JSONRPCError>(to: transport)
                    let server = Server(on: transport, onReady: { opened.resolve(client) }) { (call: Call) in
                        switch call {
                        case .add(let left, let right): .value(left + right)
                        }
                    }
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await server.run() }
                        group.addTask { try await opened.outcome()?.get().run() ?? client.close() }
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

private let add = RemoteMethod<Addition, Int>("add")

// --- [BENCHMARKS] ----------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    let drain = { @Sendable (streams: [AsyncStream<Int>]) async in
        await streams.concurrentMap(maxConcurrent: streams.count) { stream in await stream.reduce(0) { next, message in message == next ? next + 1 : .min } }
    }

    [1, 16].forEach { count in
        BenchmarkCase(
            "broadcast-messages", "drained", count, "readers", moves: [.counted, .timed], input: { _ in Array(0..<1_024) },
            run: .asynchronous { messages in
                let broadcast = Broadcast<Int>()
                let streams = (0..<count).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(messages.count)) }
                async let read = drain(streams)
                messages.forEach(broadcast.yield)
                broadcast.finish()
                return await read
            }
        ) { messages, read in read == Array(repeating: messages.count, count: count) }.register()
    }

    BenchmarkCase(
        "broadcast-messages", "slow-reader", 16, "readers", moves: [.counted, .timed], input: { _ in Array(0..<1_024) },
        run: .asynchronous { messages in
            let broadcast = Broadcast<Int>()
            let streams = (1..<16).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(messages.count)) }
            let slow = broadcast.stream(bufferingNewest: 8)
            async let read = drain(streams)
            messages.forEach(broadcast.yield)
            broadcast.finish()
            let kept = await slow.reduce(into: [(missed: Int, element: Int)]()) { kept, message in kept.append(message) }
            return (read: await read, kept: kept)
        }
    ) { messages, answer in
        answer.read == Array(repeating: messages.count, count: 15) && answer.kept.map(\.element) == messages.suffix(8)
            && answer.kept.map(\.missed) == [messages.count - 8] + Array(repeating: 0, count: 7)
    }.register()

    [1, 64].forEach { count in
        BenchmarkCase(
            "answer-requests", "socket", count, "concurrent", moves: [.timed], input: { count in try await Socket(concurrent: count) },
            run: .asynchronous { socket in
                try await socket.requests.concurrentMap(maxConcurrent: socket.requests.count) { request async throws(JSONRPCError) in try await socket.connection.request(add, request) }
            }
        ) { socket, sums in socket.requests.elementsEqual(sums) { request, sum in request.left + request.right == sum } }.register { socket in try await socket.close() }
    }
}
