internal import Algorithms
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
    private static let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    private let logger: Logging.Logger
    private let manager: MetricManager?

    init(to logger: Logging.Logger, manager: MetricManager? = nil) { (self.logger, self.manager) = (logger, manager) }

    func run() async throws(HostingError) {
        let manager = self.manager ?? MetricManager()
        defer { extendLifetime(manager) }
        async let _: Void = log(manager.diagnosticReports)
        async let _: Void = log(manager.metricReports)
        try await HostingError.catching { try await gracefulShutdown() }
    }

    func log(_ reports: some AsyncSequence<DiagnosticReport, Never>) async {
        await reports.prefix(while: { _ in !Task.isCancelled }).forEach { report in
            let (level, message, stack, measures) = report.result.entry
            logger.log(level: level, message, metadata: measures.merging(report.context(stack: stack)) { stated, _ in stated }.compactMapValues(\.self))
        }
    }

    func log(_ reports: some AsyncSequence<MetricReport, Never>) async {
        await reports.prefix(while: { _ in !Task.isCancelled }).forEach { report in
            let values = report.intervalEntries.isEmpty ? [] : report.intervalEntries.fullDayEntry.values
            let daily = values.firstNonNil { value -> HitchTimeMetric? in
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
            let late = (daily?.totalHitchTime.value ?? 0) > 0 || signposts.contains { ($0.totalHitchTime?.value ?? 0) > 0 }
            lazy var encoded = Result { try Self.encoder.encode(report) }
            logger.log(level: late ? .warning : .notice, "Metrics reported by MetricKit", error: encoded.failure, metadata: report.metadata(daily, signposts: signposts, payload: encoded.success))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Logging.Logger.MetadataValue {
    fileprivate static func interval(_ time: DateInterval) -> Self { "\(time.start.formatted(.iso8601), privacy: .public)/\(time.end.formatted(.iso8601), privacy: .public)" }
    fileprivate static func milliseconds(_ duration: Measurement<UnitDuration>?) -> Self? { duration.map { duration in .stringConvertible(duration.converted(to: .milliseconds).value) } }
    fileprivate static func bytes(_ storage: Measurement<UnitInformationStorage>?) -> Self? { storage.map { storage in .stringConvertible(storage.converted(to: .bytes).value) } }
    fileprivate static func shown(_ value: String?) -> Self? { value.map { .attributed($0, attributes: [LogPrivacy.public]) } }
}

extension DiagnosticReport {
    fileprivate func context(stack: CallStackTree?) -> [String: Logging.Logger.MetadataValue?] {
        let running = environment.signpostData.lazy.map { signpost in "\(signpost.category).\(signpost.name)" }
        let states: [Logging.Logger.MetadataValue] = environment.states.map { state in
            .dictionary(["domain": .string(state.domain), "label": .string(state.label), "duration_ms": .stringConvertible(state.duration.converted(to: .milliseconds).value)])
        }
        return [
            "time_range": .interval(timeRange), OTelAttribute.service.version: .shown(environment.applicationVersion), OTelAttribute.process.pid: environment.pid.map { .stringConvertible($0) },
            OTelAttribute.os.buildId: .shown(environment.osVersion.buildNumber), "low_power": .stringConvertible(environment.lowPowerModeEnabled),
            "operations": running.isEmpty ? nil : .shown(running.joined(separator: ", ")), "states": states.isEmpty ? nil : .array(states), OTelAttribute.code.stacktrace: .shown(stack?.heaviest)
        ]
    }
}

extension DiagnosticResult {
    fileprivate var entry: (level: Logging.Logger.Level, message: Logging.Logger.Message, stack: CallStackTree?, measures: [String: Logging.Logger.MetadataValue?]) {
        switch self {
        case .crash(let crash):
            (
                .critical, "Crash reported by MetricKit", crash.callStackTree,
                [
                    "crash.exception_type": crash.exceptionType.map { .stringConvertible($0) }, "crash.exception_code": crash.exceptionCode.map { .stringConvertible($0) },
                    "crash.signal": crash.signal.map { .stringConvertible($0) }, "crash.termination_reason": .shown(crash.terminationReason?.rawValue),
                    "crash.termination_category": .shown(crash.terminationCategory?.rawValue), "crash.memory_region": crash.virtualMemoryRegionInfo.map(Logging.Logger.MetadataValue.string),
                    OTelAttribute.exception.type: .shown(crash.exceptionReason?.exceptionName),
                    OTelAttribute.exception.message: (crash.exceptionReason?.composedMessage).map(Logging.Logger.MetadataValue.string)
                ]
            )
        case .hang(let hang): (.error, "Hang reported by MetricKit", hang.callStackTree, ["hang.duration_ms": .milliseconds(hang.hangDuration)])
        case .cpuException(let exception):
            (
                .error, "CPU exception reported by MetricKit", exception.callStackTree,
                ["cpu.time_ms": .milliseconds(exception.totalCPUTime), "cpu.sampled_ms": .milliseconds(exception.totalSampledTime)]
            )
        case .diskWriteException(let exception): (.error, "Disk write exception reported by MetricKit", exception.callStackTree, ["disk.written_bytes": .bytes(exception.totalBytesWritten)])
        case .appLaunch(let launch): (.notice, "Launch reported by MetricKit", launch.callStackTree, ["launch.duration_ms": .milliseconds(launch.launchDuration)])
        @unknown default: (.notice, "Diagnostic of an unknown kind reported by MetricKit", nil, [:])
        }
    }
}

extension CallStackTree {
    fileprivate var heaviest: String? {
        let heavier: (CallStackFrame, CallStackFrame) -> Bool = { first, second in (first.sampleCount ?? 0) < (second.sampleCount ?? 0) }
        let attributed = callStackThreads.lazy.filter { $0.threadAttributed == true }.flatMap(\.rootFrames).max(by: heavier)
        let root = attributed ?? callStackThreads.lazy.flatMap(\.rootFrames).max(by: heavier)
        return root.flatMap { root in
            let frames = sequence(first: root) { frame in frame.subFrames.max(by: heavier) }.compactMap { frame in
                let image = frame.binaryName(from: self) ?? frame.binaryUUID?.uuidString
                return frame.offsetIntoBinaryTextSegment.map { offset in StackFrame(image: image, imageOffset: offset).description } ?? image ?? frame.address.map { "0x\(String($0, radix: 16))" }
            }
            return frames.isEmpty ? nil : frames.joined(separator: "\n")
        }
    }
}

extension MetricReport {
    fileprivate func metadata(_ daily: HitchTimeMetric?, signposts: [SignpostIntervalMetric], payload: Data?) -> Logging.Logger.Metadata {
        let context: [String: Logging.Logger.MetadataValue?] = [
            "time_range": .interval(timeRange), OTelAttribute.service.version: .shown(environment?.latestApplicationVersion), OTelAttribute.os.buildId: .shown(environment?.osVersion.buildNumber),
            "state_limit_exceeded": environment?.hasExceededStateLimit == true ? .stringConvertible(true) : nil,
            "multiple_versions": environment?.includesMultipleApplicationVersions == true ? .stringConvertible(true) : nil, "low_power": environment.map { .stringConvertible($0.lowPowerModeEnabled) },
            "report": payload.map { .string(String(decoding: $0, as: UTF8.self)) }
        ]
        let summary = context.merging(Self.hitch(daily?.totalHitchTime, daily?.totalAnimationTime, daily?.ratio)) { stated, _ in stated }.compactMapValues(\.self)
        return signposts.isEmpty ? summary : summary.merging(Self.intervals(signposts)) { stated, _ in stated }
    }

    private static func intervals(_ signposts: [SignpostIntervalMetric]) -> Logging.Logger.Metadata {
        let intervals: [Logging.Logger.MetadataValue] = signposts.map { metric in
            let fields: [String: Logging.Logger.MetadataValue?] = [
                "category": .shown(metric.signpostCategory), "name": .shown(metric.signpostName), "count": .stringConvertible(metric.totalCount), "cpu.time_ms": .milliseconds(metric.cpuTime),
                "disk.written_bytes": .bytes(metric.logicalWrites), "memory.average_bytes": .bytes(metric.averageMemory?.average)
            ]
            let hitch = Self.hitch(metric.totalHitchTime, metric.totalAnimationTime, metric.hitchTimeRatio)
            return .dictionary(fields.merging(hitch) { stated, _ in stated }.compactMapValues(\.self))
        }
        let names: String = signposts.map { metric in "\(metric.signpostCategory).\(metric.signpostName)" }.joined(separator: ", ")
        let total = signposts.reduce(Int128.zero) { count, metric in count + Int128(metric.totalCount) }
        return [
            "signpost.interval_count": .stringConvertible(intervals.count), "signpost.total_count": .stringConvertible(total), "signpost.names": .attributed(names, attributes: [LogPrivacy.public]),
            "signpost.intervals": .array(intervals)
        ]
    }

    private static func hitch(_ time: Measurement<UnitDuration>?, _ animation: Measurement<UnitDuration>?, _ ratio: Measurement<HitchTimeRatio>?) -> [String: Logging.Logger.MetadataValue?] {
        [
            "hitch.total_ms": .milliseconds(time), "hitch.animation_ms": .milliseconds(animation),
            "hitch.ratio_ms_per_s": ratio.map { ratio in .stringConvertible(ratio.converted(to: .baseUnit()).value) }
        ]
    }
}
