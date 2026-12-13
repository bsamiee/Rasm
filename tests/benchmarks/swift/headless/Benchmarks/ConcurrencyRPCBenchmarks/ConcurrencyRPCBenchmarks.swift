internal import Benchmark
internal import BenchmarkSupport
internal import Concurrency
internal import Encoding
internal import Foundation
internal import JSONRPC

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage private struct ConcurrencyRPCBenchmarkError: DomainError { @ErrorReason enum Reason { case coding(CodingError) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func envelope(_ index: Int) -> JSONValue {
    switch index % 3 {
    case 0: .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(index)), "method": .string("window.focus"), "params": .object(["windowId": .integer(Int128(index * 17)), "raise": .bool(true)])])
    case 1: .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(index)), "result": .object(["ok": .bool(true), "frame": .array([.integer(0), .integer(0), .integer(1_280), .integer(800)])])])
    default:
        .object([
            "jsonrpc": .string("2.0"), "id": .integer(Int128(index)),
            "error": .object(["code": .integer(Int128(JSONRPCError.ErrorObject.Code.invalidParams)), "message": .string("invalid params \(index)")])
        ])
    }
}

private func transportChunks(frames: Int, chunkBytes: Int) throws(ConcurrencyRPCBenchmarkError) -> [Data] {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    let stream = try ConcurrencyRPCBenchmarkError.catching(as: ConcurrencyRPCBenchmarkError.Reason.coding) { () throws(CodingError) in
        try (0..<frames).map { index throws(CodingError) in try JSONLines.encode(envelope(index), using: encoder) }.reduce(into: Data()) { stream, line in stream.append(line) }
    }
    return stride(from: 0, to: stream.count, by: chunkBytes).map { start in Data(stream[start..<min(start + chunkBytes, stream.count)]) }
}

private func faults(_ count: Int) -> [JSONRPCError] {
    (0..<count).map { index in
        let reason: JSONRPCError.Reason =
            switch index % 6 {
            case 0: .refused(.init(code: -32_000 - index % 100, message: "refused-\(index)", data: .integer(Int128(index))))
            case 1: .timedOut(.milliseconds(100 + index))
            case 2: .overflow(limit: 16_384)
            case 3: .atCapacity
            case 4: .closed
            default: .cancelled
            }
        return JSONRPCError(reason)
    }
}

private func failures(_ count: Int) -> [any Error] {
    (0..<count).map { index -> any Error in
        switch index % 5 {
        case 0: CancellationError()
        case 1: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "frame \(index)"))
        case 2: EncodingError.invalidValue(index, EncodingError.Context(codingPath: [], debugDescription: "frame \(index)"))
        case 3: JSONRPCError(.closed)
        default: URLError(.networkConnectionLost)
        }
    }
}

// --- [WORKLOADS]

private func encodedFaults(_ faults: [JSONRPCError], using encoder: JSONEncoder) throws(ConcurrencyRPCBenchmarkError) -> [Data] {
    try ConcurrencyRPCBenchmarkError.catching(as: ConcurrencyRPCBenchmarkError.Reason.coding) { () throws(CodingError) in
        try faults.map { fault throws(CodingError) in try JSONLines.encode(EncodedError(error: fault, causes: .nest), using: encoder) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let load = 1_024
    [1, 4, 16].forEach { subscribers in
        Benchmark("Broadcast.yield", configuration: .init(tags: ["subscribers": "\(subscribers)", "messages": "\(load)"])) { benchmark, payloads in
            let broadcast = Broadcast<UInt64>()
            let streams = (0..<subscribers).map { _ in broadcast.stream(bufferingPolicy: .bufferingOldest(payloads.count)) }
            let received = await withTaskGroup { group in
                streams.forEach { stream in group.addTask { await stream.reduce(0) { received, _ in received + 1 } } }
                benchmark.startMeasurement()
                payloads.forEach(broadcast.yield)
                broadcast.finish()
                return await group.reduce(0, +)
            }
            benchmark.stopMeasurement()
            received == subscribers * payloads.count ? blackHole(received) : benchmark.error("Broadcast did not deliver every payload to every subscriber")
        } setup: {
            (0..<UInt64(load)).map { index in index &* 0x9E37_79B9_7F4A_7C15 }
        }
    }
    [64, 4_096].forEach { chunkBytes in
        Benchmark("JSONLines.chunks", configuration: .init(tags: ["frames": "\(load)", "chunkBytes": "\(chunkBytes)"])) { benchmark, chunks in
            let (source, feed) = AsyncStream<Data>.makeStream()
            chunks.forEach { chunk in feed.yield(chunk) }
            feed.finish()
            benchmark.startMeasurement()
            let frames = try await JSONLines.chunks(source, maxBytes: 16_384).reduce(0) { framed, _ in framed + 1 }
            benchmark.stopMeasurement()
            frames == load ? blackHole(frames) : benchmark.error("JSONLines did not frame every message across chunk boundaries")
        } setup: {
            try transportChunks(frames: load, chunkBytes: chunkBytes)
        }
    }
    Benchmark("JSONRPCError.encode", configuration: .init(tags: ["faults": "\(load)"])) { _, fixture in
        blackHole(try encodedFaults(fixture.faults, using: fixture.encoder))
    } setup: {
        (faults: faults(load), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
    }
    Benchmark("JSONRPCError.reason", configuration: .init(tags: ["failures": "\(load)"])) { _, input in
        blackHole(input.map(JSONRPCError.reason(classifying:)))
    } setup: {
        failures(load)
    }
}
