internal import CoreFoundation
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import IOKit.pwr_mgt
internal import System
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private func load(_ processors: [SIMD4<UInt32>] = [], free: Result<Int, HostError> = .success(0), swapped: UInt64 = 0, _ edit: (inout vm_statistics64) -> Void = { _ in }) -> SystemLoad {
    var memory = vm_statistics64()
    edit(&memory)
    var swap = xsw_usage()
    swap.xsu_used = swapped
    return SystemLoad(processors: processors, vmStatistics: memory, swapUsage: swap, memoryFreePercentage: free, loadAverage: .zero)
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

    @Test(arguments: [(2, 8, true), (2, 7, false), (2, 4, false), (0, 0, true)] as [(natural_t, Int, Bool)]) func processorTicksNeedFourCountsEachAndReleaseTheirBufferOnce(
        processors: natural_t, words: Int, isWhole: Bool
    ) {
        let released = Recorded<Int>()
        let buffer = UnsafeMutablePointer<integer_t>.allocate(capacity: 8)
        unsafe buffer.initialize(repeating: 3, count: 8)
        defer { unsafe buffer.deallocate() }
        let ticks = Result { () throws(HostError) in
            try unsafe SystemLoad.processorTicks(
                reading: { count, loads, size in
                    (count, size) = (processors, mach_msg_type_number_t(words))
                    unsafe loads = buffer
                    return KERN_SUCCESS
                },
                releasing: { _, size in
                    released.append(Int(size))
                    return KERN_SUCCESS
                })
        }
        let expected = HostError.size(.systemLoad, expected: 4 * Int(processors), read: words)
        expectNoDifference(ticks, isWhole ? .success(Array(repeating: SIMD4(repeating: 3), count: Int(processors))) : .failure(expected))
        expectNoDifference(released.elements, [words * 4])
    }

    @Test(arguments: [0, 1, 103]) func memoryCountsShortOfTheRecordAreRefused(words: Int) throws {
        func counts(filling filled: Int) throws(HostError) -> vm_statistics64 {
            try unsafe SystemLoad.statistics(as: vm_statistics64.self, for: .vmStatistics) { buffer, count in
                unsafe buffer?.update(repeating: 0, count: Int(count))
                unsafe buffer?.pointee = 9
                count = mach_msg_type_number_t(filled)
                return KERN_SUCCESS
            }
        }
        let whole = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
        expectNoDifference(try counts(filling: whole).free_count, 9)
        #expect(throws: HostError.size(.vmStatistics, expected: whole, read: words)) { try counts(filling: words) }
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
