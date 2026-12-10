internal import Encoding
internal import Foundation
package import Logging
internal import MetricKit
internal import OTelSemanticConventions
package import ServiceLifecycle

// --- [SERVICES] ------------------------------------------------------------------------

package struct MetricKitReports: Service {
    private let manager = MetricManager()
    private let encoder = JSONLines.encoder()
    private let logger: Logging.Logger

    package init(to logger: Logging.Logger) { self.logger = logger }

    package func run() async throws {
        await cancelWhenGracefulShutdown {
            async let diagnostics: Void = log(manager.diagnosticReports)
            await log(manager.metricReports)
            await diagnostics
        }
        try await gracefulShutdown()
    }

    func log(_ reports: some AsyncSequence<MetricReport, Never>) async {
        await log(reports) { report in
            let results = (report.intervalEntries.map(\.values) + report.stateEntries.map(\.values)).joined()
            let empty: (hitch: (seconds: Double, animation: Double, ratio: Double)?, count: Int, names: [String]) = (nil, 0, [])
            let totals = results.reduce(into: empty) { totals, result in
                let sample: (seconds: Double, animation: Double, ratio: Double)
                switch result {
                    case .hitchTime(let metric):
                        sample = (
                            metric.totalHitchTime.converted(to: .seconds).value,
                            metric.totalAnimationTime.converted(to: .seconds).value,
                            metric.ratio.converted(to: .baseUnit()).value,
                        )
                    case .signpostInterval(let metric):
                        totals.count += metric.totalCount
                        totals.names.append("\(metric.signpostCategory).\(metric.signpostName)")
                        guard metric.totalHitchTime != nil || metric.totalAnimationTime != nil || metric.hitchTimeRatio != nil else { return }
                        sample = (
                            metric.totalHitchTime?.converted(to: .seconds).value ?? 0,
                            metric.totalAnimationTime?.converted(to: .seconds).value ?? 0,
                            metric.hitchTimeRatio?.converted(to: .baseUnit()).value ?? 0,
                        )
                    default: return
                }
                totals.hitch = totals.hitch.map { prior in (prior.seconds + sample.seconds, prior.animation + sample.animation, max(prior.ratio, sample.ratio)) } ?? sample
            }
            let hitchMetadata: Logging.Logger.Metadata =
                totals.hitch.map { hitch in
                    [
                        "hitch.total_ms": .stringConvertible(hitch.seconds * 1000),
                        "hitch.animation_ms": .stringConvertible(hitch.animation * 1000),
                        "hitch.max_ratio_ms_per_s": .stringConvertible(hitch.ratio),
                    ]
                } ?? [:]
            let signpostMetadata: Logging.Logger.Metadata =
                totals.names.isEmpty
                ? [:]
                : [
                    "signpost.interval_count": .stringConvertible(totals.names.count),
                    "signpost.total_count": .stringConvertible(totals.count),
                    "signpost.names": "\(totals.names.joined(separator: ", "), privacy: .public)",
                ]
            let extra = hitchMetadata.merging(signpostMetadata) { _, added in added }
            let level: Logging.Logger.Level = (totals.hitch?.seconds ?? 0) > 0 ? .warning : .notice
            return (level, "Metrics reported by MetricKit", report.environment?.latestApplicationVersion, nil, extra)
        }
    }

    func log(_ reports: some AsyncSequence<DiagnosticReport, Never>) async {
        for await report in reports {
            let base: [String: Logging.Logger.MetadataValue?] = [
                "time_range": "\(report.timeRange.start.formatted(.iso8601), privacy: .public)/\(report.timeRange.end.formatted(.iso8601), privacy: .public)",
                OTelAttribute.service.version: "\(report.environment.applicationVersion, privacy: .public)",
                OTelAttribute.process.pid: report.environment.pid.map(Logging.Logger.MetadataValue.stringConvertible),
            ]
            let entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, tree: CallStackTree)
            switch report.result {
                case .crash: continue
                case .hang(let hang): entry = (.error, "Hang of \(hang.hangDuration.formatted()) reported by MetricKit", hang.callStackTree)
                case .cpuException(let exception):
                    let (cpu, sampled): (String, String) = (exception.totalCPUTime.formatted(), exception.totalSampledTime.formatted())
                    entry = (.error, "CPU exception reported by MetricKit: \(cpu) of CPU time over \(sampled) sampled", exception.callStackTree)
                case .diskWriteException(let exception):
                    entry = (.error, "Disk write exception reported by MetricKit: \(exception.totalBytesWritten.formatted(.byteCount(style: .file))) written", exception.callStackTree)
                case .appLaunch(let launch): entry = (.notice, "Launch of \(launch.launchDuration.formatted()) reported by MetricKit", launch.callStackTree)
                @unknown default:
                    logger.notice("Diagnostic of an unknown kind reported by MetricKit", metadata: base.compactMapValues(\.self))
                    continue
            }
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

    func log<Report: Encodable>(
        _ reports: some AsyncSequence<Report, Never>,
        as entry: (Report) -> (level: Logging.Logger.Level, message: Logging.Logger.Message, version: String?, pid: pid_t?, extra: Logging.Logger.Metadata)?,
    ) async {
        for await report in reports {
            guard case (let level, let message, let version, let pid, let extra)? = entry(report) else { continue }
            let base: Logging.Logger.Metadata = [
                OTelAttribute.service.version: version.map { stated in "\(stated, privacy: .public)" },
                OTelAttribute.process.pid: pid.map(Logging.Logger.MetadataValue.stringConvertible),
            ]
            .compactMapValues(\.self)
            let fields = base.merging(extra) { _, added in added }
            do {
                let body = try encoder.encode(report)
                logger.log(level: level, message, metadata: fields.merging(["report": .string(String(decoding: body, as: UTF8.self))]) { _, body in body })
            } catch {
                logger.log(level: level, message, error: error, metadata: fields)
            }
        }
    }
}
