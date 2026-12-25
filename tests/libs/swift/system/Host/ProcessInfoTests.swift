internal import CustomDump
internal import Darwin
internal import Foundation
internal import Host
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ProcessInfoTests {
    private let process = ProcessInfo.processInfo

    @Test func statesTheVersionAndBuildFoundationDescribes() throws {
        let version = process.operatingSystemVersion
        let numbers = try process.operatingSystemProductVersion.split(separator: ".").compactMap { number in Int(number) }
        expectNoDifference(numbers + Array(repeating: 0, count: 3 - numbers.count), [version.majorVersion, version.minorVersion, version.patchVersion])
        #expect(try process.operatingSystemVersionString.contains(process.operatingSystemBuild))
    }

    @Test func countsTheProcessorsFoundationCounts() throws {
        let levels = try process.performanceLevels
        expectNoDifference(levels.reduce(0) { count, level in count + level.logicalCPUMax }, process.processorCount)
        expectNoDifference(levels.reduce(0) { count, level in count + level.logicalCPU }, process.activeProcessorCount)
    }

    @Test func readsTheNameOfTheMachineWithoutTheNetwork() throws {
        var machine = utsname()
        let read = unsafe uname(&machine)
        expectNoDifference(read, 0)
        let name = withUnsafeBytes(of: machine.nodename) { bytes in unsafe String(decoding: bytes.prefix { byte in byte != 0 }, as: UTF8.self) }
        expectNoDifference(try process.nodeName, name)
    }
}
