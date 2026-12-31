internal import Concurrency
internal import Encoding
internal import Foundation
internal import Logging
internal import MetricKit
internal import OTelSemanticConventions
internal import Processes
internal import ServiceLifecycle

// --- [TYPES] ---------------------------------------------------------------------------

struct MetricKitReports: Service {
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let logger: Logging.Logger

    init(to logger: Logging.Logger) { self.logger = logger }

    func run() async throws(HostingError) {
        let manager = MetricManager()
        defer { extendLifetime(manager) }
        await cancelWhenGracefulShutdown {
            async let diagnostics: Void = log(manager.diagnosticReports)
            await log(manager.metricReports)
            await diagnostics
        }
        try await HostingError.catching { try await gracefulShutdown() }
    }

    func log(_ reports: some AsyncSequence<DiagnosticReport, Never>) async {
        await reports.forEach { report in
            let (level, message, measures) = report.result.entry
            logger.log(level: level, message, metadata: measures.merging(report.context) { stated, _ in stated }.compactMapValues(\.self))
        }
    }

    func log(_ reports: some AsyncSequence<MetricReport, Never>) async {
        await reports.forEach { report in
            let (level, measures) = report.entry
            let metadata = measures.merging(report.context) { stated, _ in stated }
            let message: Logging.Logger.Message = "Metrics reported by MetricKit"
            switch Result(catching: { try encoder.encode(report) }) {
            case .success(let body):
                logger.log(level: level, message, metadata: metadata.merging(["report": .string(String(decoding: body, as: UTF8.self))]) { _, body in body }.compactMapValues(\.self))
            case .failure(let error): logger.log(level: level, message, error: error, metadata: metadata.compactMapValues(\.self))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Logging.Logger.MetadataValue {
    fileprivate static func interval(_ time: DateInterval) -> Self { "\(time.start.formatted(.iso8601), privacy: .public)/\(time.end.formatted(.iso8601), privacy: .public)" }
    fileprivate static func milliseconds(_ duration: Measurement<UnitDuration>?) -> Self? { duration.map { duration in .stringConvertible(duration.converted(to: .milliseconds).value) } }
    fileprivate static func shown(_ value: (some CustomStringConvertible)?) -> Self? { value.map { value in "\(value, privacy: .public)" } }
}

extension DiagnosticReport {
    fileprivate var context: [String: Logging.Logger.MetadataValue?] {
        let running = environment.signpostData.map { signpost in "\(signpost.category).\(signpost.name)" }
        return [
            "time_range": .interval(timeRange), OTelAttribute.service.version: .shown(environment.applicationVersion), OTelAttribute.process.pid: .shown(environment.pid),
            OTelAttribute.os.buildId: .shown(environment.osVersion.buildNumber), "low_power": .shown(environment.lowPowerModeEnabled),
            "operations": running.isEmpty ? nil : .shown(running.joined(separator: ", "))
        ]
    }
}

extension DiagnosticResult {
    fileprivate var entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, measures: [String: Logging.Logger.MetadataValue?]) {
        switch self {
        case .crash(let crash):
            (
                .critical, "Crash reported by MetricKit",
                [
                    "crash.exception_type": .shown(crash.exceptionType), "crash.exception_code": .shown(crash.exceptionCode), "crash.signal": .shown(crash.signal),
                    "crash.termination_reason": .shown(crash.terminationReason?.rawValue), "crash.termination_category": .shown(crash.terminationCategory?.rawValue),
                    "crash.memory_region": crash.virtualMemoryRegionInfo.map(Logging.Logger.MetadataValue.string), OTelAttribute.exception.type: .shown(crash.exceptionReason?.exceptionName),
                    OTelAttribute.exception.message: (crash.exceptionReason?.composedMessage).map(Logging.Logger.MetadataValue.string),
                    OTelAttribute.code.stacktrace: .shown(crash.callStackTree.heaviest)
                ]
            )
        case .hang(let hang): (.error, "Hang reported by MetricKit", ["hang.duration_ms": .milliseconds(hang.hangDuration), OTelAttribute.code.stacktrace: .shown(hang.callStackTree.heaviest)])
        case .cpuException(let exception):
            (
                .error, "CPU exception reported by MetricKit",
                [
                    "cpu.time_ms": .milliseconds(exception.totalCPUTime), "cpu.sampled_ms": .milliseconds(exception.totalSampledTime),
                    OTelAttribute.code.stacktrace: .shown(exception.callStackTree.heaviest)
                ]
            )
        case .diskWriteException(let exception):
            (
                .error, "Disk write exception reported by MetricKit",
                ["disk.written_bytes": .stringConvertible(exception.totalBytesWritten.converted(to: .bytes).value), OTelAttribute.code.stacktrace: .shown(exception.callStackTree.heaviest)]
            )
        case .appLaunch(let launch):
            (.notice, "Launch reported by MetricKit", ["launch.duration_ms": .milliseconds(launch.launchDuration), OTelAttribute.code.stacktrace: .shown(launch.callStackTree.heaviest)])
        @unknown default: (.notice, "Diagnostic of an unknown kind reported by MetricKit", [:])
        }
    }
}

extension CallStackTree {
    fileprivate var heaviest: String? {
        let heavier: (CallStackFrame, CallStackFrame) -> Bool = { first, second in (first.sampleCount ?? 0) < (second.sampleCount ?? 0) }
        let thread = callStackThreads.first { thread in thread.threadAttributed == true } ?? callStackThreads.first
        return thread?.rootFrames.max(by: heavier).flatMap { root in
            let frames = sequence(first: root) { frame in frame.subFrames.max(by: heavier) }.compactMap { frame in
                let image = frame.binaryName(from: self) ?? frame.binaryUUID?.uuidString
                return frame.offsetIntoBinaryTextSegment.map { offset in StackFrame(image: image, imageOffset: offset).description } ?? image ?? frame.address.map { "0x\(String($0, radix: 16))" }
            }
            return frames.isEmpty ? nil : frames.joined(separator: "\n")
        }
    }
}

extension MetricReport {
    fileprivate var context: [String: Logging.Logger.MetadataValue?] {
        [
            "time_range": .interval(timeRange), OTelAttribute.service.version: .shown(environment?.latestApplicationVersion), OTelAttribute.os.buildId: .shown(environment?.osVersion.buildNumber),
            "low_power": .shown(environment?.lowPowerModeEnabled)
        ]
    }

    fileprivate var entry: (level: Logging.Logger.Level, measures: [String: Logging.Logger.MetadataValue?]) {
        let values = intervalEntries.isEmpty ? [] : intervalEntries.fullDayEntry.values
        let hitches: [HitchTimeMetric] = values.compactMap { value in
            switch value {
            case .hitchTime(let metric): metric
            default: nil
            }
        }
        let signposts: [SignpostIntervalMetric] = values.compactMap { value in
            switch value {
            case .signpostInterval(let metric): metric
            default: nil
            }
        }
        let late = hitches.contains { $0.totalHitchTime.value > 0 } || signposts.contains { ($0.totalHitchTime?.value ?? 0) > 0 }
        let intervals: [Logging.Logger.MetadataValue] = signposts.map { metric in
            let fields: [String: Logging.Logger.MetadataValue?] = ["category": .shown(metric.signpostCategory), "name": .shown(metric.signpostName), "count": .stringConvertible(metric.totalCount)]
            return .dictionary(fields.merging(Self.hitch(metric.totalHitchTime, metric.totalAnimationTime, metric.hitchTimeRatio)) { stated, _ in stated }.compactMapValues(\.self))
        }
        let summed: [String: Logging.Logger.MetadataValue?] = [
            "signpost.interval_count": .stringConvertible(signposts.count),
            "signpost.total_count": .stringConvertible(signposts.reduce(Int128.zero) { total, metric in total + Int128(metric.totalCount) }),
            "signpost.names": .shown(signposts.map { metric in "\(metric.signpostCategory).\(metric.signpostName)" }.joined(separator: ", ")), "signpost.intervals": .array(intervals)
        ]
        return (
            late ? .warning : .notice,
            Self.hitch(hitches.first?.totalHitchTime, hitches.first?.totalAnimationTime, hitches.first?.ratio).merging(signposts.isEmpty ? [:] : summed) { stated, _ in stated }
        )
    }

    private static func hitch(_ time: Measurement<UnitDuration>?, _ animation: Measurement<UnitDuration>?, _ ratio: Measurement<HitchTimeRatio>?) -> [String: Logging.Logger.MetadataValue?] {
        [
            "hitch.total_ms": .milliseconds(time), "hitch.animation_ms": .milliseconds(animation),
            "hitch.ratio_ms_per_s": ratio.map { ratio in .stringConvertible(ratio.converted(to: .baseUnit()).value) }
        ]
    }
}
