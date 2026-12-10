import CustomDump
import Foundation
import InMemoryLogging
import Logging
import MetricKit
import Testing

@testable import Telemetry

// --- [CONSTANTS] -----------------------------------------------------------------------

private let tree = #"{"callStackThreads":[],"callStackPerThread":true,"binaryInfo":[]}"#
private let environment =
    #""timeRange":{"begin":0,"end":1},"environment":{"regionFormat":"US","osVersion":{"platform":"macOS","number":"27.2","buildNumber":"27C5"},"deviceType":"Mac16,1","#
    + #""platformArchitecture":"arm64e","lowPowerModeEnabled":false,"isTestFlightApp":false,"applicationVersion":"1.4","applicationBuildVersion":"14","pid":312,"#
    + #""bundleIdentifier":"app.rasm.relay","signpostData":[],"states":[]}"#
private let diagnostics = [
    #"{"crashDiagnostic":{"callStackTree":\#(tree),"exceptionType":1,"exceptionCode":24,"signal":11},\#(environment)}"#,
    #"{"hangDiagnostic":{"callStackTree":\#(tree),"hangDuration":{"value":2.5,"unit":"s"}},\#(environment)}"#,
]

private func makeMetricReportJSON(hitchSeconds: Double) -> String {
    #"{"stateEntries":[],"intervalEntries":[{"states":[],"duration":{"value":60,"unit":"s"},"values":[{"hitchTimeMetric":{"ratio":{"value":12.5,"unit":"\#(HitchTimeRatio.baseUnit().symbol)"},"totalHitchTime":{"value":\#(hitchSeconds),"unit":"s"},"totalAnimationTime":{"value":60.0,"unit":"s"}}}]}],"timeRange":{"begin":0,"end":60},"environment":{"regionFormat":"US","osVersion":{"platform":"macOS","number":"27.3","buildNumber":"27C47"},"deviceType":"Mac16,1","platformArchitecture":"arm64e","lowPowerModeEnabled":false,"isTestFlightApp":false,"applicationBuildVersion":"14","bundleIdentifier":"app.rasm.relay","latestApplicationVersion":"1.4","includesMultipleApplicationVersions":false,"hasExceededStateLimit":false}}"#
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct MetricKitReportsTests {
    @Test
    func logsEachReportAtItsOwnLevelWithItsBodyOrItsEncodingFailure() async {
        let store = InMemoryLogHandler()
        let reports = MetricKitReports(to: Logger(label: String(reflecting: Self.self)) { _ in store })
        let (stream, continuation) = AsyncStream.makeStream(of: Double.self)
        continuation.yield(2.5)
        continuation.yield(.nan)
        continuation.finish()
        await reports.log(stream) { _ in (.critical, "MetricKit hang report", "1.4", 312, [:]) }
        expectNoDifference(store.entries.map { entry in "\(entry.level) \(entry.message)" }, ["critical MetricKit hang report", "critical MetricKit hang report"])
        expectNoDifference(
            store.entries.map { entry in entry.metadata.mapValues(\.description) },
            [["service.version": "1.4", "process.pid": "312", "report": "2.5"], ["service.version": "1.4", "process.pid": "312"]],
        )
        expectNoDifference(store.entries.map { entry in entry.error.map { error in String(reflecting: type(of: error)) } }, [nil, "Swift.EncodingError"])
    }

    @Test
    func leavesCrashesToTheCrashReportReaderAndLogsEveryOtherDiagnosticWithItsMeasureAndTimeRange() async throws {
        let store = InMemoryLogHandler()
        let reports = MetricKitReports(to: Logger(label: String(reflecting: Self.self)) { _ in store })
        let decoded = try diagnostics.map { json in try JSONDecoder().decode(MetricKit.DiagnosticReport.self, from: Data(json.utf8)) }
        let hang = try #require(decoded.lazy.compactMap { (report: MetricKit.DiagnosticReport) -> HangDiagnostic? in if case .hang(let hang) = report.result { hang } else { nil } }.first)
        let (stream, continuation) = AsyncStream.makeStream(of: MetricKit.DiagnosticReport.self)
        for report in decoded { continuation.yield(report) }
        continuation.finish()
        await reports.log(stream)
        expectNoDifference(store.entries.map { entry in "\(entry.level) \(entry.message)" }, ["error Hang of \(hang.hangDuration.formatted()) reported by MetricKit"])
        expectNoDifference(store.entries.map { entry in entry.metadata.keys.sorted() }, [["process.pid", "service.version", "time_range"]])
        expectNoDifference(
            store.entries.map { entry in entry.metadata.filter { key, _ in key != "time_range" }.mapValues(\.description) },
            [["process.pid": "312", "service.version": "1.4"]],
        )
    }

    @Test
    func logsMetricReportsWithHitchTimeMetricsAtWarningWhenHitchingAndNoticeWhenZero() async throws {
        let store = InMemoryLogHandler()
        let reports = MetricKitReports(to: Logger(label: String(reflecting: Self.self)) { _ in store })
        let hitching = try JSONDecoder().decode(MetricReport.self, from: Data(makeMetricReportJSON(hitchSeconds: 0.75).utf8))
        let smooth = try JSONDecoder().decode(MetricReport.self, from: Data(makeMetricReportJSON(hitchSeconds: 0.0).utf8))
        let (stream, continuation) = AsyncStream.makeStream(of: MetricReport.self)
        continuation.yield(hitching)
        continuation.yield(smooth)
        continuation.finish()
        await reports.log(stream)

        expectNoDifference(store.entries.map(\.level), [.warning, .notice])
        expectNoDifference(store.entries.first?.metadata["hitch.total_ms"]?.description, "750.0")
        expectNoDifference(store.entries.first?.metadata["hitch.animation_ms"]?.description, "60000.0")
        expectNoDifference(store.entries.first?.metadata["hitch.max_ratio_ms_per_s"]?.description, "12.5")
        expectNoDifference(store.entries.first?.metadata["service.version"]?.description, "1.4")
    }

    @Test
    func logsSignpostIntervalMetricsAndTriggersWarningWhenSignpostHitchesAreNonZero() async throws {
        let store = InMemoryLogHandler()
        let reports = MetricKitReports(to: Logger(label: String(reflecting: Self.self)) { _ in store })
        let unit = HitchTimeRatio.baseUnit().symbol
        let smoothJSON = #"""
            {"stateEntries":[],"intervalEntries":[{"states":[],"duration":{"value":60,"unit":"s"},"values":[{"signpostIntervalMetric":{"signpostName":"grab","signpostCategory":"Capture","totalCount":4,"signpostDuration":{"buckets":[]},"totalHitchTime":{"value":0,"unit":"s"},"totalAnimationTime":{"value":1.5,"unit":"s"},"hitchTimeRatio":{"value":0,"unit":"\#(unit)"}}}]}],"timeRange":{"begin":0,"end":60},"environment":{"regionFormat":"US","osVersion":{"platform":"macOS","number":"27.3","buildNumber":"27C47"},"deviceType":"Mac16,1","platformArchitecture":"arm64e","lowPowerModeEnabled":false,"isTestFlightApp":false,"applicationBuildVersion":"14","bundleIdentifier":"app.rasm.relay","latestApplicationVersion":"1.4","includesMultipleApplicationVersions":false,"hasExceededStateLimit":false}}
            """#
        let hitchingJSON = #"""
            {"stateEntries":[],"intervalEntries":[{"states":[],"duration":{"value":60,"unit":"s"},"values":[{"signpostIntervalMetric":{"signpostName":"render","signpostCategory":"Effects","totalCount":2,"signpostDuration":{"buckets":[]},"totalHitchTime":{"value":0.25,"unit":"s"},"totalAnimationTime":{"value":2.0,"unit":"s"},"hitchTimeRatio":{"value":125.0,"unit":"\#(unit)"}}}]}],"timeRange":{"begin":0,"end":60},"environment":{"regionFormat":"US","osVersion":{"platform":"macOS","number":"27.3","buildNumber":"27C47"},"deviceType":"Mac16,1","platformArchitecture":"arm64e","lowPowerModeEnabled":false,"isTestFlightApp":false,"applicationBuildVersion":"14","bundleIdentifier":"app.rasm.relay","latestApplicationVersion":"1.4","includesMultipleApplicationVersions":false,"hasExceededStateLimit":false}}
            """#
        let smooth = try JSONDecoder().decode(MetricReport.self, from: Data(smoothJSON.utf8))
        let hitching = try JSONDecoder().decode(MetricReport.self, from: Data(hitchingJSON.utf8))
        let (stream, continuation) = AsyncStream.makeStream(of: MetricReport.self)
        continuation.yield(smooth)
        continuation.yield(hitching)
        continuation.finish()
        await reports.log(stream)

        expectNoDifference(store.entries.map(\.level), [.notice, .warning])
        expectNoDifference(store.entries.first?.metadata["signpost.interval_count"]?.description, "1")
        expectNoDifference(store.entries.first?.metadata["signpost.total_count"]?.description, "4")
        expectNoDifference(store.entries.first?.metadata["signpost.names"]?.description, "Capture.grab")
        expectNoDifference(store.entries.last?.metadata["hitch.total_ms"]?.description, "250.0")
        expectNoDifference(store.entries.last?.metadata["hitch.max_ratio_ms_per_s"]?.description, "125.0")
        expectNoDifference(store.entries.last?.metadata["signpost.names"]?.description, "Effects.render")
    }
}
