internal import Benchmark
internal import BenchmarkSupport
internal import Concurrency
internal import Encoding
internal import Foundation
internal import RPC

// --- [MODELS] --------------------------------------------------------------------------

private struct BroadcastFixture: Sendable {
    let subscriberCount: Int
    let messageCount: Int
    let payloads: [UInt64]
}

private struct FramingFixture: Sendable {
    let chunks: [Data]
    let expectedLines: Int
}

private struct RPCFaultFixture: Sendable { let errors: [RPCError] }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeBroadcastFixture(for regime: Regime) -> BroadcastFixture {
    let (subscribers, messages): (Int, Int) =
        switch regime {
        case .easy: (2, 128)
        case .hard: (16, 1_024)
        }
    var prng = DeterministicPRNG(seed: 0xC00C_0001)
    let payloads: [UInt64] = (0..<messages).map { _ in prng.next() }
    return BroadcastFixture(subscriberCount: subscribers, messageCount: messages, payloads: payloads)
}

private func makeFramingFixture(for regime: Regime) throws -> FramingFixture {
    let (frameCount, chunkSize): (Int, Int) =
        switch regime {
        case .easy: (64, 1_024)
        case .hard: (1_024, 64)
        }
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    let streamBytes: Data = try (0..<frameCount).reduce(into: Data(capacity: frameCount * 128)) { buffer, index in
        let envelope: JSONValue =
            switch index % 3 {
            case 0:
                .object([
                    "jsonrpc": .string("2.0"), "id": .integer(Int128(index)), "method": .string("window.focus"), "params": .object(["windowId": .integer(Int128(index * 17)), "raise": .bool(true)])
                ])
            case 1:
                .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(index)), "result": .object(["ok": .bool(true), "frame": .array([.integer(0), .integer(0), .integer(1_280), .integer(800)])])])
            default: .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(index)), "error": .object(["code": .integer(-32_602), "message": .string("invalid params #\(index)")])])
            }
        buffer.append(try JSONLines.encode(envelope, using: encoder))
    }
    let offsets = stride(from: 0, to: streamBytes.count, by: chunkSize)
    let chunks: [Data] = offsets.map { start in
        let end = min(start + chunkSize, streamBytes.count)
        return Data(streamBytes[start..<end])
    }
    return FramingFixture(chunks: chunks, expectedLines: frameCount)
}

private func makeRPCFaultFixture(for regime: Regime) -> RPCFaultFixture {
    let count: Int =
        switch regime {
        case .easy: 64
        case .hard: 1_024
        }
    let errors: [RPCError] = (0..<count).map { index in
        let reason: RPCError.Reason =
            switch index % 5 {
            case 0: .refused(JSONRPCError(code: -32_000 - (index % 100), message: "refused-\(index)", data: .integer(Int128(index))))
            case 1: .timedOut(.milliseconds(100 + index))
            case 2: .atCapacity
            case 3: .closed
            default: .cancelled
            }
        return RPCError(subject: "rpc.method.\(index % 12)", reason: reason)
    }
    return RPCFaultFixture(errors: errors)
}

// --- [WORKLOADS]

private func measureBroadcastFanOut(_ fixture: BroadcastFixture) async -> Int {
    let broadcast = Broadcast<UInt64>()
    let streams: [AsyncStream<UInt64>] = (0..<fixture.subscriberCount).map { _ in broadcast.stream(bufferingPolicy: .unbounded) }
    let perSubscriberDigests: [Int] = await withTaskGroup(of: Int.self) { group in
        streams.forEach { stream in
            group.addTask {
                let digest = await stream.reduce(into: Hasher()) { digest, value in digest.combine(value) }
                return digest.finalize()
            }
        }
        fixture.payloads.forEach(broadcast.yield)
        broadcast.finish()
        return await group.reduce(into: []) { collected, value in collected.append(value) }
    }
    let firstDigest = perSubscriberDigests.first ?? 0
    precondition(perSubscriberDigests.count == fixture.subscriberCount && perSubscriberDigests.allSatisfy { value in value == firstDigest }, "Broadcast fan-out digest parity across all subscribers")
    var digest = Hasher()
    digest.combine(fixture.subscriberCount)
    digest.combine(firstDigest)
    return digest.finalize()
}

private func measureJSONLinesFraming(_ fixture: FramingFixture) async throws -> Int {
    let (rawStream, continuation) = AsyncStream<Data>.makeStream()
    fixture.chunks.forEach { chunk in continuation.yield(chunk) }
    continuation.finish()

    let decoder = JSONDecoder()
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    var framedLines = try await JSONLines.chunks(rawStream, maxBytes: 16_384).reduce(into: (count: 0, digest: Hasher())) { measured, line in
        let message = try JSONLines.decode(JSONValue.self, from: line, using: decoder)
        let framed = try JSONLines.encode(message, using: encoder)
        measured.count += 1
        measured.digest.combine(framed.count)
        measured.digest.combine(framed.prefix(12))
    }
    precondition(framedLines.count == fixture.expectedLines, "JSONLines.chunks reassembled frame count")
    framedLines.digest.combine(framedLines.count)
    return framedLines.digest.finalize()
}

private func measureRPCFaultClassification(_ fixture: RPCFaultFixture) throws -> Int {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    var digest = Hasher()
    let counts: (refused: Int, timedOut: Int) = try fixture.errors.reduce(into: (refused: 0, timedOut: 0)) { tally, fault in
        let line = try JSONLines.encode(EncodedError(error: fault, causes: .nest), using: encoder)
        switch fault.reason {
        case .refused(let rpcError):
            tally.refused += 1
            digest.combine(rpcError.code)
        case .timedOut: tally.timedOut += 1
        case .transport, .closed, .atCapacity, .decodingFailed, .malformed, .encodingFailed, .cancelled: break
        }
        digest.combine(line.count)
    }
    digest.combine(counts.refused)
    digest.combine(counts.timedOut)
    return digest.finalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    register("Concurrency/BroadcastFanOut", over: .regimes, profile: .async, maxIterations: 200, build: makeBroadcastFixture) { fixture, _ in await measureBroadcastFanOut(fixture) }
    register("RPC/JSONLinesFraming", over: .regimes, profile: .async, maxIterations: 150, build: makeFramingFixture) { fixture, _ in try await measureJSONLinesFraming(fixture) }
    register("RPC/FaultClassificationAndEncoding", over: .regimes, profile: .alloc, maxIterations: 300, build: makeRPCFaultFixture) { fixture, _ in try measureRPCFaultClassification(fixture) }
}
