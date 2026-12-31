internal import CoreFoundation
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import IOKit.pwr_mgt
internal import System
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private func load(
    _ processors: [SIMD4<UInt32>] = [], size: Int = MemoryLayout<vm_statistics64>.size, free: Result<Int, HostError> = .success(0), swapped: UInt64 = 0,
    _ edit: (inout vm_statistics64) -> Void = { _ in }
) -> SystemLoad {
    var memory = vm_statistics64()
    edit(&memory)
    var swap = xsw_usage()
    swap.xsu_used = swapped
    return SystemLoad(processors: processors, vmStatistics: memory, statisticsSize: size, swapUsage: swap, memoryFreePercentage: free, loadAverage: .zero)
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
            start: load(swapped: 128) { memory in (memory.free_count, memory.faults) = (100, .max) },
            end: load(swapped: 640) { memory in (memory.free_count, memory.faults, memory.swapins) = (40, 1, 2) })
        expectNoDifference(interval.count(\.swapUsage.xsu_used), 512)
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

    @Test func eachKernelRevisionPublishesOnlyItsMeasuredPrefix() throws {
        let additions: [KeyPath<vm_statistics64, UInt64>] = [\.decompressions, \.swapped_count, \.total_tag_storage_pages, \.speculative_pages_created, \.swap_count, \.executable_count]
        let prefixes = try additions.map { field in try #require(MemoryLayout<vm_statistics64>.offset(of: field)) } + [MemoryLayout<vm_statistics64>.size]
        try prefixes.enumerated().forEach { revision, size in
            let sample = load(size: size)
            let stored = try wire(sample)["vmStatistics"]
            let measured = additions.compactMap { field in sample[field] }
            expectNoDifference(measured, Array(repeating: 0, count: revision))
            #expect((sample.vmStatistics != nil) == (revision == additions.count))
            let keys = ["decompressions", "swapped_count", "total_tag_storage_pages", "speculative_pages_created", "swap_count", "executable_count"]
            expectNoDifference(keys.filter { key in stored?[key] != nil }, Array(keys.prefix(revision)))
        }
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
        #expect(throws: HostError.system(.systemLoad, .ioError)) {
            try SystemLoad.loadAverage { _ in
                errno = EIO
                return -1
            }
        }
    }

    @Test func anAdvisoryKeepsEachLevelItCanReadBesideOneItCannot() {
        let levels = SystemLoad.Advisory.constraints(in: [
            kIOSystemLoadAdvisoryCombinedLevelKey: 1, kIOSystemLoadAdvisoryUserLevelKey: 3, kIOSystemLoadAdvisoryThermalLevelKey: "hot", kIOSystemLoadAdvisoryBatteryLevelKey: 17
        ])
        expectNoDifference(
            levels,
            [
                .combined: .success(.bad), .user: .success(.great), .thermal: .failure(.mistyped(.advisoryField(kIOSystemLoadAdvisoryThermalLevelKey), CFStringGetTypeID())),
                .battery: .failure(.unrecognized(.advisoryField(kIOSystemLoadAdvisoryBatteryLevelKey), "17"))
            ])
    }
}
