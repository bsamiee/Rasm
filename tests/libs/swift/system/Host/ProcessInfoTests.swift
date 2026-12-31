internal import CustomDump
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct ProcessInfoTests {
    @Test func readsEachPerformanceLevelAndLeavesOutTheCachesItLacks() throws {
        let counts: [String: Int32] = [
            "0.physicalcpu": 6, "0.physicalcpu_max": 8, "0.logicalcpu": 6, "0.logicalcpu_max": 8, "0.l1icachesize": 196_608, "0.l2cachesize": 16_777_216, "0.cpusperl2": 4, "1.physicalcpu": 4,
            "1.physicalcpu_max": 4, "1.logicalcpu": 4, "1.logicalcpu_max": 4
        ]
        let names = ["hw.perflevel0.name": Data(terminated: "Performance"), "hw.perflevel1.name": Data(terminated: "Efficiency"), "hw.nperflevels": Data(native: 2)]
        let values = Dictionary(uniqueKeysWithValues: counts.map { field, count in ("hw.perflevel\(field)", Data(native: count)) }).merging(names) { count, _ in count }
        let levels = try ProcessInfo.PerformanceLevel.all { name in Sysctl(name, answering: values) }
        expectNoDifference(levels.map(\.name), ["Performance", "Efficiency"])
        expectNoDifference(levels.map { level in [level.logicalCPU, level.logicalCPUMax] }, [[6, 8], [4, 4]])
        expectNoDifference(levels.map { level in [level.l1ICacheSize, level.l2CacheSize, level.l3CacheSize, level.cpusPerL2] }, [[196_608, 16_777_216, nil, 4], [nil, nil, nil, nil]])
    }

    @Test func passesTheWaitForAHostIdentifierWholeAndRefusesOneItCannotState() throws {
        let identifier = try #require(UUID(uuidString: "0D3F0B1E-58A6-4E6A-9C2B-1D8D5A0E7C11"))
        var waits: [[Int]] = []
        let read = { (limit: Duration?) throws(HostError) in
            try ProcessInfo.processInfo.hostUUID(waiting: limit) { wait throws(Errno) in
                waits.append([wait.tv_sec, wait.tv_nsec])
                return identifier.uuid
            }
        }
        expectNoDifference(try ([nil, .seconds(1.25)] as [Duration?]).map(read), [identifier, identifier])
        let refused: [Duration] = [.zero, .seconds(-1), Duration(secondsComponent: 0, attosecondsComponent: 500_000_000), Duration(secondsComponent: Int64(UInt32.max) + 1, attosecondsComponent: 0)]
        refused.forEach { limit in
            let seconds: Double = limit / Duration.seconds(1)
            #expect(throws: HostError.outOfRange(.hostUUID, seconds)) { try read(limit) }
        }
        expectNoDifference(waits, [[0, 0], [1, 250_000_000]])
        #expect(throws: HostError.system(.hostUUID, .wouldBlock)) { try ProcessInfo.processInfo.hostUUID(waiting: nil) { _ throws(Errno) in throw .wouldBlock } }
    }

    @Test func anActivityEndsOnceWithItsOwnTokenThoughItsWorkFails() async {
        let token = NSObject()
        var ended: [Bool] = []
        await #expect(throws: Refusal()) {
            try await ProcessInfo.processInfo.withActivity(
                options: .userInitiated, reason: "work", begin: { _, _ in token }, end: { held in ended.append(held === token) },
                { () async throws(Refusal) in
                    #expect(ended.isEmpty)
                    throw Refusal()
                })
        }
        expectNoDifference(ended, [true])
    }
}
