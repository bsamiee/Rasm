internal import BenchmarkSupport
internal import Concurrency
internal import Darwin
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
        try Task.checkCancellation()
        let opened = Deferred<Connection<JSONRPCError>, any Error>()
        let lifetime = Task {
            let result = await Result { () async throws(any Error) in
                try await URL(filePath: _PATH_TMP, directoryHint: .isDirectory).withTemporaryDirectory { directory async throws(any Error) in
                    let transport = Transport.socket(directory.appending(component: "rpc.sock"))
                    let client = Connection<JSONRPCError>(to: transport)
                    defer { client.close() }
                    let server = Server(on: transport, onReady: { opened.resolve(client) }) { (call: Call) in
                        switch call {
                        case .add(let left, let right): .value(left + right)
                        }
                    }
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await server.run() }
                        group.addTask { _ = try await opened.outcome()?.get().run() }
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
            try Task.checkCancellation()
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
    let broadcasts: [(regime: String, readers: Int, newest: Int?)] = [("drained", 1, nil), ("drained", 16, nil), ("slow-reader", 16, 8)]
    broadcasts.forEach { regime, readers, newest in
        let active = readers - (newest == nil ? 0 : 1)
        BenchmarkCase(
            "broadcast-messages", regime, readers, "readers", moves: [.counted, .timed], input: { _ in Array(0..<1_024) },
            run: .asynchronous { messages in
                let broadcast = Broadcast<Int>()
                let streams = (0..<active).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(messages.count)) }
                let slow = newest.map { broadcast.stream(bufferingNewest: $0) }
                async let read = streams.concurrentMap(maxConcurrent: active) { stream in
                    await stream.reduce((count: 0, sum: 0, ordered: true)) { read, message in (read.count + 1, read.sum + message, read.ordered && message == read.count) }
                }
                messages.forEach(broadcast.yield)
                broadcast.finish()
                let kept = await slow?.reduce(into: [(missed: Int, element: Int)]()) { kept, message in kept.append(message) }
                return (read: await read, kept: kept)
            }
        ) { messages, answer in
            let total = messages.reduce(0, +)
            let complete = answer.read.count == active && answer.read.allSatisfy { $0.ordered && $0.count == messages.count && $0.sum == total }
            switch (newest, answer.kept) {
            case (nil, nil): return complete
            case (let limit?, let kept?):
                let suffix = messages.suffix(limit)
                return complete && kept.elementsEqual(suffix.indices) { message, index in message.element == messages[index] && message.missed == (index == suffix.startIndex ? suffix.startIndex : 0) }
            default: return false
            }
        }.register()
    }

    [1, 64].forEach { count in
        BenchmarkCase(
            "answer-requests", "socket", count, "concurrent", moves: [.timed], input: { try await Socket(concurrent: $0) },
            run: .asynchronous { socket in
                try await socket.requests.concurrentMap(maxConcurrent: socket.requests.count) { request async throws(JSONRPCError) in try await socket.connection.request(add, request) }
            }
        ) { socket, sums in sums.elementsEqual(socket.requests) { sum, request in sum == request.left + request.right } }.register { socket in try await socket.close() }
    }
}
