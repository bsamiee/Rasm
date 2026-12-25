internal import CustomDump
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
        + #""binaryInfo":["\#(binary)",{"uuid":"\#(binary)","name":"Editor"}]}"#
    let report =
        #"{"\#(name)":{"callStackTree":\#(tree),\#(fields)},"timeRange":{"begin":0,"end":1},"environment":{\#(environment),"applicationVersion":"1.4","pid":312,"signpostData":[],"states":[]}}"#
    return try JSONDecoder().decode(DiagnosticReport.self, from: Data(report.utf8))
}

private func metrics(_ values: String...) throws -> MetricReport {
    let report =
        #"{"stateEntries":[],"intervalEntries":[{"states":[],"duration":{"value":60,"unit":"s"},"values":[\#(values.joined(separator: ","))]}],"timeRange":{"begin":0,"end":60},"environment":{\#(environment),"#
        + #""latestApplicationVersion":"1.4","includesMultipleApplicationVersions":false,"hasExceededStateLimit":false}}"#
    return try JSONDecoder().decode(MetricReport.self, from: Data(report.utf8))
}

private func hitches(_ milliseconds: Int, ratio: Double) -> String {
    #"{"hitchTimeMetric":{"ratio":{"value":\#(ratio),"unit":"\#(HitchTimeRatio.baseUnit().symbol)"},"totalHitchTime":{"value":\#(milliseconds),"unit":"ms"},"totalAnimationTime":{"value":3,"unit":"s"}}}"#
}

private func signpost(_ name: String, count: Int, hitching milliseconds: Int) -> String {
    #"{"signpostIntervalMetric":{"signpostName":"span","signpostCategory":"\#(name)","totalCount":\#(count),"signpostDuration":{"buckets":[]},"totalHitchTime":{"value":\#(milliseconds),"unit":"ms"},"#
        + #""totalAnimationTime":{"value":2,"unit":"s"},"hitchTimeRatio":{"value":\#(milliseconds / 2),"unit":"\#(HitchTimeRatio.baseUnit().symbol)"}}}"#
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MetricKitReportsTests {
    private let store = InMemoryLogHandler()
    private var reports: MetricKitReports { MetricKitReports(to: Logger(label: "") { _ in store }) }

    private var logged: [String: [String: String]] {
        Dictionary(
            uniqueKeysWithValues: store.entries.map { entry in ("\(entry.level) \(entry.message)", entry.metadata.mapValues(\.description).filter { key, _ in key != "report" && key != "time_range" })
            })
    }

    @Test func logsEveryDiagnosticWithItsCauseAndTheHeaviestStack() async throws {
        let frames =
            #"{"binaryUUID":"<binary>","offsetIntoBinaryTextSegment":16,"sampleCount":9,"subFrames":[{"binaryUUID":"<binary>","offsetIntoBinaryTextSegment":32,"sampleCount":2,"subFrames":[]},"#
            + #"{"offsetIntoBinaryTextSegment":48,"sampleCount":7,"subFrames":[]}]}"#
        let found = try [
            diagnostic("crashDiagnostic", #""exceptionType":1,"exceptionCode":24,"signal":11"#), diagnostic("hangDiagnostic", #""hangDuration":{"value":2.5,"unit":"s"}"#, frames: frames),
            diagnostic("cpuExceptionDiagnostic", #""totalCPUTime":{"value":90,"unit":"s"},"totalSampledTime":{"value":180,"unit":"s"}"#),
            diagnostic("appLaunchDiagnostic", #""launchDuration":{"value":750,"unit":"ms"}"#)
        ]
        await reports.log(
            AsyncStream { continuation in
                found.forEach { report in continuation.yield(report) }
                continuation.finish()
            })
        let shared = ["process.pid": "312", "service.version": "1.4", "os.build_id": "27C5", "low_power": "true"]
        let expected: [String: [String: String]] = [
            "critical Crash reported by MetricKit": ["crash.exception_type": "1", "crash.exception_code": "24", "crash.signal": "11"],
            "error Hang reported by MetricKit": ["hang.duration_ms": "2500.0", "code.stacktrace": "Editor + 0x10\n0x30"],
            "error CPU exception reported by MetricKit": ["cpu.time_ms": "90000.0", "cpu.sampled_ms": "180000.0"], "notice Launch reported by MetricKit": ["launch.duration_ms": "750.0"]
        ]
        expectNoDifference(logged, expected.mapValues { fields in fields.merging(shared) { stated, _ in stated } })
    }

    @Test(arguments: [
        (values: [], level: Logging.Logger.Level.notice, fields: [:]), ([hitches(0, ratio: 0)], .notice, ["hitch.total_ms": "0.0", "hitch.animation_ms": "3000.0", "hitch.max_ratio_ms_per_s": "0.0"]),
        ([signpost("grab", count: 4, hitching: 250)], .warning, ["signpost.interval_count": "1", "signpost.total_count": "4", "signpost.names": "grab.span"]),
        (
            [signpost("render", count: 2, hitching: 250), hitches(750, ratio: 250), signpost("grab", count: 3, hitching: 0)], .warning,
            [
                "hitch.total_ms": "750.0", "hitch.animation_ms": "3000.0", "hitch.max_ratio_ms_per_s": "250.0", "signpost.interval_count": "2", "signpost.total_count": "5",
                "signpost.names": "render.span, grab.span"
            ]
        )
    ]) func logsADayOfMetricsAsAWarningWhenFramesCameLate(values: [String], level: Logging.Logger.Level, fields: [String: String]) async throws {
        let report = try metrics(values.joined(separator: ","))
        await reports.log(
            AsyncStream { continuation in
                continuation.yield(report)
                continuation.finish()
            })
        expectNoDifference(store.entries.map(\.level), [level])
        let shared = ["service.version": "1.4", "os.build_id": "27C5", "low_power": "true"]
        expectNoDifference(logged.values.first?.filter { key, _ in key != "signpost.intervals" }, fields.merging(shared) { stated, _ in stated })
    }
}
