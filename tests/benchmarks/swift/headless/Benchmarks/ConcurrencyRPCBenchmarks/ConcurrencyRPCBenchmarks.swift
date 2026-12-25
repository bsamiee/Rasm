internal import BenchmarkSupport
internal import Concurrency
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

private func connected() async throws(any Error) -> Connection<JSONRPCError> {
    let socket = URL(filePath: "/tmp/\(String(UInt64.random(in: .min ... .max), radix: 36)).sock")
    let (readiness, ready) = AsyncThrowingStream<Void, any Error>.makeStream()
    let server = Server(on: .socket(socket), onReady: { ready.yield() }, answer)
    let connection = Connection(to: .socket(socket), failure: \.self)
    Task { do { try await server.run() } catch { ready.finish(throwing: error) } }
    _ = try await readiness.first { _ in true }
    Task { do { try await connection.run() } catch { ready.finish(throwing: error) } }
    return connection
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [1, 16].forEach { count in
        BenchmarkCase("broadcast-messages", "drained", count, "readers", moves: [.counted, .timed]) { _ in
            Array(0..<1_024)
        } run: { messages in
            let broadcast = Broadcast<Int>()
            let streams = (0..<count).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(messages.count)) }
            return await withTaskGroup(of: Int.self) { group in
                streams.forEach { stream in group.addTask { await stream.reduce(0) { sum, message in sum + message } } }
                messages.forEach(broadcast.yield)
                broadcast.finish()
                return await group.reduce(into: []) { sums, sum in sums.append(sum) }
            }
        } check: { messages, sums in
            sums == Array(repeating: messages.count * (messages.count - 1) / 2, count: count)
        }.register()
    }
    [1, 64].forEach { count in
        BenchmarkCase("answer-requests", "socket", count, "concurrent", moves: [.timed]) { _ in
            try await connected()
        } run: { connection in
            try await withThrowingTaskGroup(of: Int.self) { group in
                (0..<count).map { left in Addition(left: left, right: 1_000) }.forEach { addition in group.addTask { try await connection.request(add, addition) } }
                return try await group.reduce(into: Set<Int>()) { sums, sum in sums.insert(sum) }
            }
        } check: { _, sums in
            sums == Set(1_000..<1_000 + count)
        }.register()
    }
}
