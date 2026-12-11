internal import Benchmark
internal import BenchmarkSupport
internal import Concurrency
internal import Encoding
internal import Errors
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

private struct RPCFaultFixture: Sendable {
    let errors: [DomainError<RPCReason>]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeBroadcastFixture(for regime: Regime) -> BroadcastFixture {
    let (subscribers, messages): (Int, Int) =
        switch regime {
            case .easy: (2, 128)
            case .hard: (16, 1_024)
        }
    var prng = DeterministicPRNG(seed: 0xC00C_0001)
    let payloads: [UInt64] = (0..<messages).map { _ in prng.nextUInt64() }
    return BroadcastFixture(subscriberCount: subscribers, messageCount: messages, payloads: payloads)
}

private func makeFramingFixture(for regime: Regime) throws -> FramingFixture {
    let (frameCount, chunkSize): (Int, Int) =
        switch regime {
            case .easy: (64, 1_024)
            case .hard: (1_024, 64)
        }
    let encoder = JSONLines.encoder(keyOrder: .sorted)
    let streamBytes: Data = try (0..<frameCount).reduce(into: Data(capacity: frameCount * 128)) { buffer, index in
        let envelope: JSONValue =
            switch index % 3 {
                case 0:
                    .object([
                        "jsonrpc": .string("2.0"),
                        "id": .integer(Int64(index)),
                        "method": .string("window.focus"),
                        "params": .object(["windowId": .integer(Int64(index * 17)), "raise": .bool(true)]),
                    ])
                case 1:
                    .object([
                        "jsonrpc": .string("2.0"),
                        "id": .integer(Int64(index)),
                        "result": .object(["ok": .bool(true), "frame": .array([.integer(0), .integer(0), .integer(1_280), .integer(800)])]),
                    ])
                default:
                    .object([
                        "jsonrpc": .string("2.0"),
                        "id": .integer(Int64(index)),
                        "error": .object(["code": .integer(-32_602), "message": .string("invalid params #\(index)")]),
                    ])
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
    let errors: [DomainError<RPCReason>] = (0..<count).map { index in
        let reason: RPCReason =
            switch index % 5 {
                case 0: .refused(JSONRPCError(code: -32_000 - (index % 100), message: "refused-\(index)", data: .integer(Int64(index))))
                case 1: .timedOut(.milliseconds(100 + index))
                case 2: .atCapacity
                case 3: .closed
                default: .cancelled
            }
        return DomainError<RPCReason>(subject: "rpc.method.\(index % 12)", reason: reason)
    }
    return RPCFaultFixture(errors: errors)
}

// --- [WORKLOADS]

private func measureBroadcastFanOut(
    _ fixture: BroadcastFixture,
    record _: (BenchmarkMetric, Int) -> Void,
) async -> Digest {
    let broadcast = Broadcast<UInt64>()
    let streams: [AsyncStream<UInt64>] = (0..<fixture.subscriberCount).map { _ in
        broadcast.stream(bufferingPolicy: .unbounded)
    }
    let perSubscriberDigests: [UInt64] = await withTaskGroup(of: UInt64.self) { group in
        for stream in streams {
            group.addTask {
                var digest = Digest()
                for await value in stream {
                    digest.combine(value)
                }
                return digest.rawValue
            }
        }
        for value in fixture.payloads {
            broadcast.yield(value)
        }
        broadcast.finish()
        return await group.reduce(into: []) { collected, value in
            collected.append(value)
        }
    }
    let firstDigest = perSubscriberDigests.first ?? 0
    verifyCondition(
        perSubscriberDigests.count == fixture.subscriberCount && perSubscriberDigests.allSatisfy { value in value == firstDigest },
        label: "Broadcast fan-out digest parity across all subscribers",
    )
    return Digest.compute { digest in
        digest.combine(fixture.subscriberCount)
        digest.combine(firstDigest)
    }
}

private func measureJSONLinesFraming(
    _ fixture: FramingFixture,
    record _: (BenchmarkMetric, Int) -> Void,
) async throws -> Digest {
    let (rawStream, continuation) = AsyncStream<Data>.makeStream()
    for chunk in fixture.chunks {
        continuation.yield(chunk)
    }
    continuation.finish()

    let decoder = JSONDecoder()
    let encoder = JSONLines.encoder(keyOrder: .sorted)
    var lineCount = 0
    var digest = Digest()

    for try await line in JSONLines.chunks(rawStream, maxBytes: 16_384) {
        let message = try JSONLines.decode(JSONValue.self, from: line, using: decoder)
        let framed = try JSONLines.encode(message, using: encoder)
        lineCount += 1
        digest.combine(framed.count)
        digest.combine(bytes: framed.prefix(12))
    }
    verifyCondition(lineCount == fixture.expectedLines, label: "JSONLines.chunks reassembled frame count")
    digest.combine(lineCount)
    return digest
}

private func measureRPCFaultClassification(_ fixture: RPCFaultFixture) throws -> Digest {
    let encoder = JSONLines.encoder(keyOrder: .sorted)
    return try Digest.compute { digest in
        let counts: (refused: Int, timedOut: Int) = try fixture.errors.reduce(into: (refused: 0, timedOut: 0)) { tally, fault in
            let line = try JSONLines.encode(EncodedError(error: fault, search: .nest), using: encoder)
            switch fault.reason {
                case .refused(let rpcError):
                    tally.refused += 1
                    digest.combine(rpcError.code)
                case .timedOut:
                    tally.timedOut += 1
                case .transport, .closed, .atCapacity, .decodingFailed, .malformed, .encodingFailed, .cancelled:
                    break
            }
            digest.combine(line.count)
        }
        digest.combine(counts.refused)
        digest.combine(counts.timedOut)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerAsyncRegimes(
        "Concurrency/BroadcastFanOut",
        profile: .async,
        maxIterations: 200,
        build: makeBroadcastFixture,
        measure: measureBroadcastFanOut,
    )
    registerAsyncRegimes(
        "RPC/JSONLinesFraming",
        profile: .async,
        maxIterations: 150,
        build: makeFramingFixture,
        measure: measureJSONLinesFraming,
    )
    registerRegimes(
        "RPC/FaultClassificationAndEncoding",
        profile: .alloc,
        maxIterations: 300,
        build: makeRPCFaultFixture,
        measure: measureRPCFaultClassification,
    )
}
