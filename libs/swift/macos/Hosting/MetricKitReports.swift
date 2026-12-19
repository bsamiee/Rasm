internal import Algorithms
internal import Concurrency
internal import Encoding
internal import Foundation
internal import Logging
internal import MetricKit
internal import OTelSemanticConventions
internal import ServiceLifecycle

// --- [SERVICES] ------------------------------------------------------------------------

struct MetricKitReports: Service {
    private let manager = MetricManager()
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let logger: Logging.Logger

    init(to logger: Logging.Logger) { self.logger = logger }

    func run() async throws(HostingError) {
        await cancelWhenGracefulShutdown {
            async let diagnostics: Void = log(manager.diagnosticReports)
            await log(manager.metricReports)
            await diagnostics
        }
        try await HostingError.catching { try await gracefulShutdown() }
    }

    func log(_ reports: some AsyncSequence<MetricReport, Never>) async {
        await reports.forEach { report in
            let results = report.intervalEntries.first.map { _ in report.intervalEntries.fullDayEntry.values } ?? []
            let hitch: HitchTimeMetric? = results.firstNonNil { result in
                switch result {
                case .hitchTime(let metric): metric
                default: nil
                }
            }
            let signposts: [SignpostIntervalMetric] = results.compactMap { result in
                switch result {
                case .signpostInterval(let metric): metric
                default: nil
                }
            }
            let intervals: [Logging.Logger.MetadataValue] = signposts.map { metric in
                .dictionary(
                    ["category": "\(metric.signpostCategory, privacy: .public)", "name": "\(metric.signpostName, privacy: .public)", "count": .stringConvertible(metric.totalCount)].merging(
                        hitchFields(metric.totalHitchTime, metric.totalAnimationTime, metric.hitchTimeRatio)
                    ) { primary, _ in primary })
            }
            let scope = signposts.map { metric in "\(metric.signpostCategory).\(metric.signpostName)" }.joined(separator: ", ")
            let signpostFields: Logging.Logger.Metadata =
                signposts.isEmpty
                ? [:]
                : [
                    "signpost.interval_count": .stringConvertible(signposts.count),
                    "signpost.total_count": .stringConvertible(signposts.reduce(Int128.zero) { total, metric in total + Int128(metric.totalCount) }), "signpost.names": "\(scope, privacy: .public)",
                    "signpost.intervals": .array(intervals)
                ]
            let extra = hitchFields(hitch?.totalHitchTime, hitch?.totalAnimationTime, hitch?.ratio).merging(signpostFields) { primary, _ in primary }
            let hitching = (hitch?.totalHitchTime.value ?? 0) > 0 || signposts.contains { metric in (metric.totalHitchTime?.value ?? 0) > 0 }
            let level: Logging.Logger.Level = hitching ? .warning : .notice
            log(report, as: (level, "Metrics reported by MetricKit", report.environment?.latestApplicationVersion, nil, extra))
        }
    }

    private func hitchFields(_ time: Measurement<UnitDuration>?, _ animation: Measurement<UnitDuration>?, _ ratio: Measurement<HitchTimeRatio>?) -> Logging.Logger.Metadata {
        [
            "hitch.total_ms": time.map { .stringConvertible($0.converted(to: .milliseconds).value) }, "hitch.animation_ms": animation.map { .stringConvertible($0.converted(to: .milliseconds).value) },
            "hitch.max_ratio_ms_per_s": ratio.map { .stringConvertible($0.converted(to: .baseUnit()).value) }
        ].compactMapValues(\.self)
    }

    func log(_ reports: some AsyncSequence<DiagnosticReport, Never>) async {
        await reports.forEach { report in
            let base: [String: Logging.Logger.MetadataValue?] = [
                "time_range": "\(report.timeRange.start.formatted(.iso8601), privacy: .public)/\(report.timeRange.end.formatted(.iso8601), privacy: .public)",
                OTelAttribute.service.version: "\(report.environment.applicationVersion, privacy: .public)",
                OTelAttribute.process.pid: report.environment.pid.map(Logging.Logger.MetadataValue.stringConvertible)
            ]
            let diagnostic: (level: Logging.Logger.Level, message: Logging.Logger.Message, tree: CallStackTree?)? =
                switch report.result {
                case .crash: nil
                case .hang(let hang): (.error, "Hang of \(hang.hangDuration.formatted()) reported by MetricKit", hang.callStackTree)
                case .cpuException(let exception):
                    (.error, "CPU exception reported by MetricKit: \(exception.totalCPUTime.formatted()) of CPU time over \(exception.totalSampledTime.formatted()) sampled", exception.callStackTree)
                case .diskWriteException(let exception):
                    (.error, "Disk write exception reported by MetricKit: \(exception.totalBytesWritten.formatted(.byteCount(style: .file))) written", exception.callStackTree)
                case .appLaunch(let launch): (.notice, "Launch of \(launch.launchDuration.formatted()) reported by MetricKit", launch.callStackTree)
                @unknown default: (.notice, "Diagnostic of an unknown kind reported by MetricKit", nil)
                }
            diagnostic.map { entry in
                let stack: Logging.Logger.MetadataValue? = entry.tree.flatMap { tree in
                    let heavier: (CallStackFrame, CallStackFrame) -> Bool = { first, second in (first.sampleCount ?? 0) < (second.sampleCount ?? 0) }
                    let thread = tree.callStackThreads.first { $0.threadAttributed == true } ?? tree.callStackThreads.first
                    return thread?.rootFrames.max(by: heavier).map { root in
                        let lines = sequence(first: root) { $0.subFrames.max(by: heavier) }.map { frame in
                            let binary = frame.binaryName(from: tree) ?? frame.binaryUUID?.uuidString ?? "unnamed binary"
                            return frame.offsetIntoBinaryTextSegment.map { offset in "\(binary) + 0x\(String(offset, radix: 16))" } ?? binary
                        }
                        return "\(lines.joined(separator: "\n"), privacy: .public)"
                    }
                }
                logger.log(level: entry.level, entry.message, metadata: base.merging([OTelAttribute.code.stacktrace: stack]) { _, value in value }.compactMapValues(\.self))
            }
        }
    }

    func log<Report: Encodable>(_ report: Report, as entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, version: String?, pid: pid_t?, extra: Logging.Logger.Metadata)) {
        let base: Logging.Logger.Metadata = [
            OTelAttribute.service.version: entry.version.map { stated in "\(stated, privacy: .public)" }, OTelAttribute.process.pid: entry.pid.map(Logging.Logger.MetadataValue.stringConvertible)
        ].compactMapValues(\.self)
        let fields = base.merging(entry.extra) { _, added in added }
        switch Result(catching: { try encoder.encode(report) }) {
        case .success(let body): logger.log(level: entry.level, entry.message, metadata: fields.merging(["report": .string(String(decoding: body, as: UTF8.self))]) { _, body in body })
        case .failure(let error): logger.log(level: entry.level, entry.message, error: error, metadata: fields)
        }
    }
}
