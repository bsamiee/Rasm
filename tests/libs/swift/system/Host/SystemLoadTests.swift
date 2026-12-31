internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import IOKit.pwr_mgt
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private func load(
    _ processors: [SIMD4<UInt32>] = [], size: Int = MemoryLayout<vm_statistics64>.size, free: Result<Int, HostError> = .success(0), _ edit: (inout vm_statistics64) -> Void = { _ in }
) -> SystemLoad {
    var memory = vm_statistics64()
    edit(&memory)
    return SystemLoad(processors: processors, vmStatistics: memory, statisticsSize: size, swapUsage: xsw_usage(), memoryFreePercentage: free, loadAverage: .zero)
}

private func wire(_ value: some Encodable) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct SystemLoadTests {
    @Test(
        arguments: [
            ([[100, 100, 100, 0]], [[130, 110, 160, 0]], 0.6, [0.6]), ([[.max, 0, .max - 1, 0]], [[0, 0, 1, 0]], 0.75, [0.75]),
            ([[0, 0, 0, 0], [0, 0, 0, 0]], [[1, 0, 1, 0], [0, 0, 6, 0]], 0.875, [0.5, 1]), ([[1, 2, 3, 4]], [[1, 2, 3, 4]], nil, [nil]), ([[1, 2, 3, 4]], [[1, 2, 3, 4], [5, 6, 7, 8]], nil, [nil, nil])
        ] as [([SIMD4<UInt32>], [SIMD4<UInt32>], Double?, [Double?])]) func weighsTheIdleShareByTheTicksOfEachProcessor(start: [SIMD4<UInt32>], end: [SIMD4<UInt32>], idle: Double?, idles: [Double?])
    {
        let interval = SystemLoad.Interval(start: load(start), end: load(end))
        expectNoDifference(interval.processorIdle, idle)
        expectNoDifference(interval.processorsIdle, idles)
    }

    @Test func countsAGaugeThatFellAndACounterThatWrapped() throws {
        let interval = SystemLoad.Interval(
            start: load { memory in (memory.free_count, memory.faults) = (100, .max) }, end: load { memory in (memory.free_count, memory.faults, memory.swapins) = (40, 1, 2) })
        expectNoDifference(interval.count(\.free_count), -60)
        expectNoDifference([interval.count(\.faults), interval.count(\.swapins)], [2, 2])
        expectNoDifference(try wire(interval)["vmStatistics"]?["free_count"], .integer(-60))
    }

    @Test func leavesOutWhatAnOlderKernelNeverFilled() throws {
        let older = try load(size: #require(MemoryLayout<vm_statistics64>.offset(of: \.swapped_count))) { memory in memory.swapouts = 3 }
        #expect(older.vmStatistics == nil)
        expectNoDifference([older[\.swapouts], older[\.swapped_count]], [3, nil])
        let pages = try wire(SystemLoad.Interval(start: older, end: load { memory in memory.swapouts = 5 }))
        expectNoDifference([pages["vmStatistics"]?["swapouts"], pages["vmStatistics"]?["swapped_count"], pages["end"]?["vmStatistics"]?["swapped_count"]], [.integer(2), nil, .integer(0)])
    }

    @Test func aFailedMemoryLevelLeavesTheRestOfItsReading() throws {
        let reading = try wire(load(free: .failure(.absent(.systemLoad))) { memory in memory.faults = 7 })
        #expect(reading["memoryFreePercentage"]?["$error"] != nil)
        expectNoDifference(reading["vmStatistics"]?["faults"], .integer(7))
        expectNoDifference(try wire(load(free: .success(50)))["memoryFreePercentage"], .integer(50))
    }

    @Test func refusesFewerLoadAveragesThanItAskedFor() throws {
        let averages = try SystemLoad.loadAverage { averages in
            averages = [1, 2, 3]
            return 3
        }
        expectNoDifference(averages, SIMD3(1, 2, 3))
        #expect(throws: HostError.size(.systemLoad, expected: 3, read: 2)) { try SystemLoad.loadAverage { _ in 2 } }
        #expect(throws: HostError.self) { try SystemLoad.loadAverage { _ in -1 } }
    }

    @Test func anAdvisoryKeepsEachLevelItCanReadBesideOneItCannot() {
        let levels = SystemLoad.Advisory.constraints(in: [kIOSystemLoadAdvisoryCombinedLevelKey: 1, kIOSystemLoadAdvisoryUserLevelKey: 3, kIOSystemLoadAdvisoryThermalLevelKey: "hot"])
        expectNoDifference(levels, [.combined: .success(.bad), .user: .success(.great), .thermal: .failure(.unrecognized(.systemLoad, "\(kIOSystemLoadAdvisoryThermalLevelKey) hot"))])
    }
}
