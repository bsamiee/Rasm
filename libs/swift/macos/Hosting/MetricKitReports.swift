internal import Encoding
internal import Concurrency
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

    func run() async throws {
        await cancelWhenGracefulShutdown {
            async let diagnostics: Void = log(manager.diagnosticReports)
            await log(manager.metricReports)
            await diagnostics
        }
        try await gracefulShutdown()
    }

    func log(_ reports: some AsyncSequence<MetricReport, Never>) async {
        await reports.forEach { report in
            let results = report.intervalEntries.first.map { _ in report.intervalEntries.fullDayEntry.values } ?? []
            let empty: (hitch: (seconds: Double, animation: Double, ratio: Double)?, count: Int, names: [String]) = (nil, 0, [])
            let totals = results.reduce(into: empty) { totals, result in
                let sample: (seconds: Double, animation: Double, ratio: Double)?
                switch result {
                case .hitchTime(let metric):
                    sample = (metric.totalHitchTime.converted(to: .seconds).value, metric.totalAnimationTime.converted(to: .seconds).value, metric.ratio.converted(to: .baseUnit()).value)
                case .signpostInterval(let metric):
                    totals.count += metric.totalCount
                    totals.names.append("\(metric.signpostCategory).\(metric.signpostName)")
                    sample =
                        switch (metric.totalHitchTime, metric.totalAnimationTime, metric.hitchTimeRatio) {
                        case (nil, nil, nil): nil
                        case let (seconds, animation, ratio): (seconds?.converted(to: .seconds).value ?? 0, animation?.converted(to: .seconds).value ?? 0, ratio?.converted(to: .baseUnit()).value ?? 0)
                        }
                default: sample = nil
                }
                totals.hitch =
                    sample.map { value in totals.hitch.map { prior in (prior.seconds + value.seconds, prior.animation + value.animation, max(prior.ratio, value.ratio)) } ?? value } ?? totals.hitch
            }
            let hitchMetadata: Logging.Logger.Metadata =
                totals.hitch.map { hitch in
                    [
                        "hitch.total_ms": .stringConvertible(hitch.seconds * 1000), "hitch.animation_ms": .stringConvertible(hitch.animation * 1000),
                        "hitch.max_ratio_ms_per_s": .stringConvertible(hitch.ratio)
                    ]
                } ?? [:]
            let signpostMetadata: Logging.Logger.Metadata =
                totals.names.isEmpty
                ? [:]
                : [
                    "signpost.interval_count": .stringConvertible(totals.names.count), "signpost.total_count": .stringConvertible(totals.count),
                    "signpost.names": "\(totals.names.joined(separator: ", "), privacy: .public)"
                ]
            let extra = hitchMetadata.merging(signpostMetadata) { _, added in added }
            let level: Logging.Logger.Level = (totals.hitch?.seconds ?? 0) > 0 ? .warning : .notice
            log(report, as: (level, "Metrics reported by MetricKit", report.environment?.latestApplicationVersion, nil, extra))
        }
    }

    func log(_ reports: some AsyncSequence<DiagnosticReport, Never>) async {
        await reports.forEach { report in
            let base: [String: Logging.Logger.MetadataValue?] = [
                "time_range": "\(report.timeRange.start.formatted(.iso8601), privacy: .public)/\(report.timeRange.end.formatted(.iso8601), privacy: .public)",
                OTelAttribute.service.version: "\(report.environment.applicationVersion, privacy: .public)",
                OTelAttribute.process.pid: report.environment.pid.map(Logging.Logger.MetadataValue.stringConvertible)
            ]
            let entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, tree: CallStackTree)?
            switch report.result {
            case .crash(let crash): entry = (.critical, "Crash reported by MetricKit", crash.callStackTree)
            case .hang(let hang): entry = (.error, "Hang of \(hang.hangDuration.formatted()) reported by MetricKit", hang.callStackTree)
            case .cpuException(let exception):
                let (cpu, sampled): (String, String) = (exception.totalCPUTime.formatted(), exception.totalSampledTime.formatted())
                entry = (.error, "CPU exception reported by MetricKit: \(cpu) of CPU time over \(sampled) sampled", exception.callStackTree)
            case .diskWriteException(let exception):
                entry = (.error, "Disk write exception reported by MetricKit: \(exception.totalBytesWritten.formatted(.byteCount(style: .file))) written", exception.callStackTree)
            case .appLaunch(let launch): entry = (.notice, "Launch of \(launch.launchDuration.formatted()) reported by MetricKit", launch.callStackTree)
            @unknown default:
                logger.notice("Diagnostic of an unknown kind reported by MetricKit", metadata: base.compactMapValues(\.self))
                entry = nil
            }
            _ = entry.map { entry in
                let heavier: (CallStackFrame, CallStackFrame) -> Bool = { first, second in (first.sampleCount ?? 0) < (second.sampleCount ?? 0) }
                let thread = entry.tree.callStackThreads.first { thread in thread.threadAttributed == true } ?? entry.tree.callStackThreads.first
                let frames = thread?.rootFrames.max(by: heavier).map { root in sequence(first: root) { frame in frame.subFrames.max(by: heavier) } }
                let stack = frames?.map { frame in
                    let binary = frame.binaryName(from: entry.tree) ?? frame.binaryUUID?.uuidString ?? "unnamed binary"
                    return frame.offsetIntoBinaryTextSegment.map { offset in "\(binary) + 0x\(String(offset, radix: 16))" } ?? binary
                }
                let fields = base.merging([OTelAttribute.code.stacktrace: stack.map { lines in "\(lines.joined(separator: "\n"), privacy: .public)" }]) { _, value in value }
                logger.log(level: entry.level, entry.message, metadata: fields.compactMapValues(\.self))
            }
        }
    }

    func log<Report: Encodable>(_ report: Report, as entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, version: String?, pid: pid_t?, extra: Logging.Logger.Metadata)) {
        let base: Logging.Logger.Metadata = [
            OTelAttribute.service.version: entry.version.map { stated in "\(stated, privacy: .public)" }, OTelAttribute.process.pid: entry.pid.map(Logging.Logger.MetadataValue.stringConvertible)
        ].compactMapValues(\.self)
        let fields = base.merging(entry.extra) { _, added in added }
        do {
            let body = try encoder.encode(report)
            logger.log(level: entry.level, entry.message, metadata: fields.merging(["report": .string(String(decoding: body, as: UTF8.self))]) { _, body in body })
        } catch { logger.log(level: entry.level, entry.message, error: error, metadata: fields) }
    }
}
