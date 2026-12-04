import CustomDump
import Foundation
import Testing

@testable import Host

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemPressureTests {
    @Test(.timeLimit(.minutes(1)))
    func readsOnSubscribeWithTheAdvisoryRegistered() async throws {
        let first = try #require(try await SystemPressure.changes().first { _ in true })
        _ = try first.get()
    }

    @Test
    func encodesTheIdleShareOfProcessorTicksAndSwapGrowthBetweenTwoReadings() throws {
        let readings: [(processor: (UInt64, UInt64, UInt64), paging: (UInt64, UInt64, UInt64))] = [((100, 100, 100), (10, 10, 100)), ((130, 110, 160), (12, 13, 140))]
        let loads = readings.map { reading -> SystemLoad in
            let processor = SIMD4<UInt32>(UInt32(reading.processor.0), UInt32(reading.processor.1), UInt32(reading.processor.2), 0)
            var memory = vm_statistics64()
            (memory.swapins, memory.swapouts, memory.faults) = reading.paging
            return SystemLoad(processors: [processor], vmStatistics: memory, swapUsage: xsw_usage(), memoryFreePercentage: 0, loadAverage: .zero)
        }
        struct Wire: Decodable, Equatable {
            let processorIdle: Double
            let processorsIdle: [Double]
            let vmStatistics: [String: Int64]
        }
        let wire = try JSONDecoder().decode(Wire.self, from: JSONEncoder().encode(SystemLoad.Interval(start: loads[0], end: loads[1])))
        let grown: [String: Int64] = wire.vmStatistics.filter { (counter: (key: String, value: Int64)) -> Bool in counter.value != 0 }
        expectNoDifference(
            Wire(processorIdle: wire.processorIdle, processorsIdle: wire.processorsIdle, vmStatistics: grown),
            Wire(processorIdle: 0.6, processorsIdle: [0.6], vmStatistics: ["faults": 40, "swapins": 2, "swapouts": 3]),
        )
    }
}
