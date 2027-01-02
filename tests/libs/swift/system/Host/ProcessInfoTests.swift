internal import CustomDump
internal import Foundation
internal import IOKit.pwr_mgt
internal import System
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct ProcessInfoTests {
    @Test func registryFlagsAndIdentifiersRespectTheirNativePropertyTypes() {
        let numbers: [NSNumber] = [false, true, 0, 1, 2, -1, 0.0, 256]
        let bytes: [UInt8?] = numbers.map { RegistryEntry.integer($0) }
        expectNoDifference(bytes, [nil, nil, 0, 1, 2, nil, nil, nil])
        expectNoDifference(numbers.map { RegistryEntry.flag($0) }, [false, true, false, true, nil, nil, nil, nil])
    }

    @Test func sharedAccessoryEvidenceCannotBridgeTwoHardwareIdentities() throws {
        let left = try #require(BluetoothDevice.Address("01-00-00-00-00-11"))
        let right = try #require(BluetoothDevice.Address("01-00-00-00-00-12"))
        let rows = [left, right].enumerated().map { index, address in
            Accessory.Record(id: index, identities: [.group("desk"), .address(address)], kind: .mouse, title: "Pointer", model: nil, isBuiltIn: false)
        }
        #expect(Accessory.Record<Int>.matches(in: rows, by: \.self, identities: [.group("desk")]).isEmpty)
        let matches = Accessory.Record<Int>.matches(in: rows, by: \.self, identities: [.group("desk"), .address(right)])
        expectNoDifference(matches.map(\.id), [1])
        #expect(Accessory.Identity.serial("000", vendor: 1) == nil)
        #expect(Accessory.Identity.serial("010", vendor: 1) != nil)
    }

    @Test func aRegistrySearchPrefersTheClosestAncestorAndStopsAtARepeatedEntry() {
        let parents: [UInt64: [UInt64]] = [1: [2, 3], 2: [4], 3: [4], 4: [1]]
        let labels: [UInt64: String] = [3: "peer", 4: "ancestor"]
        let ancestors = { (id: UInt64) in parents[id] ?? [] }
        let nearest = RegistryEntry.nearest(to: UInt64(1), by: \.self, parents: ancestors) { labels[$0] }
        expectNoDifference(nearest, "peer")
        let absent = RegistryEntry.nearest(to: UInt64(1), by: \.self, parents: ancestors) { $0 == 5 ? $0 : nil }
        #expect(absent == nil)
    }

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

    @Test func aNegativeCountOfPerformanceLevelsIsRefused() {
        #expect(throws: HostError.outOfRange(.sysctl("hw.nperflevels"), -1)) { try ProcessInfo.PerformanceLevel.all { name in Sysctl(name, answering: ["hw.nperflevels": Data(native: -1)]) } }
    }

    @Test func tellsALidThatIsAbsentOpenOrClosedFromOneItCannotRead() throws {
        #expect(ProcessInfo.Clamshell.reading([:]) == nil)
        let open = try #require(ProcessInfo.Clamshell.reading([kAppleClamshellStateKey: false]))
        let closed = try #require(ProcessInfo.Clamshell.reading([kAppleClamshellStateKey: true, kAppleClamshellCausesSleepKey: false]))
        let numeric = try #require(ProcessInfo.Clamshell.reading([kAppleClamshellStateKey: 2, kAppleClamshellCausesSleepKey: true]))
        expectNoDifference([open.isClosed, closed.isClosed, numeric.isClosed], [false, true, nil])
        expectNoDifference([open.causesSleep, closed.causesSleep, numeric.causesSleep], [nil, false, true])
        expectNoDifference([open, closed, numeric].map(\.issues.count), [0, 0, 1])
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
