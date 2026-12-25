internal import Benchmark
internal import BenchmarkSupport
internal import Concurrency
internal import Encoding
internal import Foundation
internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private func faults(_ count: Int) -> [JSONRPCError] {
    (0..<count).map { index in
        switch index % 6 {
        case 0: .refused(.init(code: .init(rawValue: -32_000 - index % 100), message: "refused-\(index)", data: .integer(Int128(index))))
        case 1: .timedOut(.milliseconds(100 + index))
        case 2: .overflow(limit: 16_384)
        case 3: .atCapacity
        case 4: .closed
        default: .cancelled
        }
    }
}

private func failures(_ count: Int) -> [any Error] {
    (0..<count).map { index -> any Error in
        switch index % 5 {
        case 0: CancellationError()
        case 1: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "frame \(index)"))
        case 2: EncodingError.invalidValue(index, EncodingError.Context(codingPath: [], debugDescription: "frame \(index)"))
        case 3: JSONRPCError.closed
        default: URLError(.networkConnectionLost)
        }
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
            switch received {
            case subscribers * payloads.count: blackHole(received)
            default: benchmark.error("Broadcast delivered \(received) of \(subscribers * payloads.count) messages")
            }
        } setup: {
            (0..<UInt64(load)).map { index in index &* 0x9E37_79B9_7F4A_7C15 }
        }
    }
    Benchmark("JSONRPCError.encode", configuration: .init(tags: ["faults": "\(load)"])) { _, fixture in
        blackHole(try fixture.faults.map { fault throws(CodingError) in try fixture.encoder.encodeLine(EncodedError(fault, causes: .nested)) })
    } setup: {
        (faults: faults(load), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))
    }
    Benchmark("JSONRPCError.init(classifying:)", configuration: .init(tags: ["failures": "\(load)"])) { _, input in
        blackHole(input.map { error in JSONRPCError(classifying: error) })
    } setup: {
        failures(load)
    }
}
