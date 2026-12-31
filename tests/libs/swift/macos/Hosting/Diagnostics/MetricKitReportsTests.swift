internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import InMemoryLogging
internal import MetricKit
internal import Testing

internal import struct Logging.Logger

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let environment =
    #""regionFormat":"US","osVersion":{"platform":"macOS","number":"27.2","buildNumber":"27C5"},"deviceType":"Mac16,1","platformArchitecture":"arm64e","lowPowerModeEnabled":true,"#
    + #""isTestFlightApp":false,"applicationBuildVersion":"14","bundleIdentifier":"example.reporting""#

private func diagnostic(_ name: String, _ fields: String, frames: String = "") throws -> DiagnosticReport {
    let binary = "9F1C2C3A-0B1D-4E5F-8A6B-7C8D9E0F1A2B"
    let tree =
        #"{"callStackThreads":[{"threadAttributed":true,"rootFrames":[\#(frames.replacing("<binary>", with: binary))]}],"callStackPerThread":true,"#
        + #""binaryInfo":[{"uuid":"\#(binary)","name":"Editor"}]}"#
    let report =
        #"{"\#(name)":{"callStackTree":\#(tree),\#(fields)},"timeRange":{"begin":0,"end":1},"environment":{\#(environment),"applicationVersion":"1.4","pid":312,"signpostData":[],"states":[]}}"#
    return try JSONDecoder().decode(DiagnosticReport.self, from: Data(report.utf8))
}

private func metrics(_ intervals: [(seconds: Int, values: [String])]) throws -> MetricReport {
    let entries = intervals.map { interval in #"{"states":[],"duration":{"value":\#(interval.seconds),"unit":"s"},"values":[\#(interval.values.joined(separator: ","))]}"# }
    let report =
        #"{"stateEntries":[],"intervalEntries":[\#(entries.joined(separator: ","))],"timeRange":{"begin":0,"end":86400},"environment":{\#(environment),"#
        + #""latestApplicationVersion":"1.4","includesMultipleApplicationVersions":false,"hasExceededStateLimit":false}}"#
    return try JSONDecoder().decode(MetricReport.self, from: Data(report.utf8))
}

private let unit = HitchTimeRatio.baseUnit().symbol

private func hitches(_ milliseconds: Int, ratio: Int) -> String {
    #"{"hitchTimeMetric":{"ratio":{"value":\#(ratio),"unit":"\#(unit)"},"totalHitchTime":{"value":\#(milliseconds),"unit":"ms"},"totalAnimationTime":{"value":3,"unit":"s"}}}"#
}

private func signpost(_ category: String, count: Int, hitching milliseconds: Int, ratio: Int) -> String {
    #"{"signpostIntervalMetric":{"signpostName":"span","signpostCategory":"\#(category)","totalCount":\#(count),"signpostDuration":{"buckets":[]},"totalHitchTime":{"value":\#(milliseconds),"unit":"ms"},"#
        + #""totalAnimationTime":{"value":2,"unit":"s"},"hitchTimeRatio":{"value":\#(ratio),"unit":"\#(unit)"}}}"#
}

private func hitch(_ milliseconds: Double, over animation: Double, ratio: Double) -> Logging.Logger.Metadata {
    ["hitch.total_ms": .stringConvertible(milliseconds), "hitch.animation_ms": .stringConvertible(animation), "hitch.ratio_ms_per_s": .stringConvertible(ratio)]
}

private func interval(_ category: String, count: Int, _ hitch: Logging.Logger.Metadata) -> Logging.Logger.MetadataValue {
    .dictionary(hitch.merging(["category": .stringConvertible(category), "name": .stringConvertible("span"), "count": .stringConvertible(count)]) { _, last in last })
}

private let daily = [signpost("render", count: 2, hitching: 250, ratio: 125), hitches(750, ratio: 250), signpost("grab", count: 3, hitching: 0, ratio: 0)]

private let dailyFields = hitch(750, over: 3000, ratio: 250).merging([
    "signpost.interval_count": .stringConvertible(2), "signpost.total_count": .stringConvertible(5), "signpost.names": .stringConvertible("render.span, grab.span"),
    "signpost.intervals": .array([interval("render", count: 2, hitch(250, over: 2000, ratio: 125)), interval("grab", count: 3, hitch(0, over: 2000, ratio: 0))])
]) { _, last in last }

private let days: [(intervals: [(seconds: Int, values: [String])], level: Logging.Logger.Level, fields: Logging.Logger.Metadata)] = [
    ([], .notice, [:]), ([(86_400, [])], .notice, [:]), ([(86_400, [hitches(0, ratio: 0)])], .notice, hitch(0, over: 3000, ratio: 0)), ([(86_400, daily)], .warning, dailyFields),
    ([(3600, [signpost("hour", count: 9, hitching: 9, ratio: 9)]), (86_400, daily)], .warning, dailyFields),
    ([(86_400, daily), (3600, [signpost("hour", count: 9, hitching: 9, ratio: 9)])], .warning, dailyFields)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct MetricKitReportsTests {
    private let store = InMemoryLogHandler()

    private var reports: MetricKitReports { MetricKitReports(to: Logger(label: "") { _ in store }) }

    @Test func logsEveryDiagnosticInOrderWithItsCauseAndHeaviestStack() async throws {
        let frames =
            #"{"binaryUUID":"<binary>","offsetIntoBinaryTextSegment":16,"sampleCount":9,"subFrames":[{"binaryUUID":"<binary>","offsetIntoBinaryTextSegment":32,"sampleCount":2,"subFrames":[]},"#
            + #"{"offsetIntoBinaryTextSegment":48,"sampleCount":7,"subFrames":[]}]}"#
        let found = try [
            diagnostic("crashDiagnostic", #""exceptionType":1,"exceptionCode":24,"signal":11"#), diagnostic("hangDiagnostic", #""hangDuration":{"value":2.5,"unit":"s"}"#, frames: frames),
            diagnostic("cpuExceptionDiagnostic", #""totalCPUTime":{"value":90,"unit":"s"},"totalSampledTime":{"value":180,"unit":"s"}"#),
            diagnostic("diskWriteExceptionDiagnostic", #""totalBytesWritten":{"value":4096,"unit":"B"}"#), diagnostic("appLaunchDiagnostic", #""launchDuration":{"value":750,"unit":"ms"}"#),
            diagnostic("appLaunchDiagnostic", #""launchDuration":{"value":2,"unit":"s"}"#)
        ]
        await reports.log(found.async)
        let shared: Logging.Logger.Metadata = [
            "process.pid": .stringConvertible(312), "service.version": .stringConvertible("1.4"), "os.build_id": .stringConvertible("27C5"), "low_power": .stringConvertible(true)
        ]
        let expected: [(level: Logging.Logger.Level, message: Logging.Logger.Message, fields: Logging.Logger.Metadata)] = [
            (.critical, "Crash reported by MetricKit", ["crash.exception_type": .stringConvertible(1), "crash.exception_code": .stringConvertible(24), "crash.signal": .stringConvertible(11)]),
            (.error, "Hang reported by MetricKit", ["hang.duration_ms": .stringConvertible(2500.0), "code.stacktrace": .stringConvertible("Editor + 0x10\n0x30")]),
            (.error, "CPU exception reported by MetricKit", ["cpu.time_ms": .stringConvertible(90_000.0), "cpu.sampled_ms": .stringConvertible(180_000.0)]),
            (.error, "Disk write exception reported by MetricKit", ["disk.written_bytes": .stringConvertible(4096.0)]),
            (.notice, "Launch reported by MetricKit", ["launch.duration_ms": .stringConvertible(750.0)]), (.notice, "Launch reported by MetricKit", ["launch.duration_ms": .stringConvertible(2000.0)])
        ]
        let logged = store.entries.map { entry in InMemoryLogHandler.Entry(level: entry.level, message: entry.message, metadata: entry.metadata.filter { key, _ in key != "time_range" }) }
        expectNoDifference(logged, expected.map { level, message, fields in .init(level: level, message: message, metadata: fields.merging(shared) { stated, _ in stated }) })
    }

    @Test(arguments: days) func logsTheWholeDayAsAWarningWhenFramesCameLate(intervals: [(seconds: Int, values: [String])], level: Logging.Logger.Level, fields: Logging.Logger.Metadata) async throws {
        try await reports.log([metrics(intervals)].async)
        let entry = try #require(store.entries.first)
        let shared: Logging.Logger.Metadata = ["service.version": .stringConvertible("1.4"), "os.build_id": .stringConvertible("27C5"), "low_power": .stringConvertible(true)]
        expectNoDifference(entry.level, level)
        expectNoDifference(entry.metadata.filter { key, _ in key != "report" && key != "time_range" }, fields.merging(shared) { stated, _ in stated })
        let body = try #require(entry.metadata["report"])
        expectNoDifference(LogPrivacy.of(body), .private)
        expectNoDifference(try JSONDecoder().decode(JSONValue.self, from: Data(body.description.utf8))["intervalEntries"]?.array?.count, intervals.count)
    }
}
