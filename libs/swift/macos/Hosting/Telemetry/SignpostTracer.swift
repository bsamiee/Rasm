internal import Instrumentation
internal import MetricKit
internal import Synchronization
internal import Tracing

internal import class os.OSSignpostIntervalState
internal import struct os.OSSignposter

// --- [TYPES] ---------------------------------------------------------------------------

final class SignpostTracer: Tracer {
    private enum Active: InstrumentationContextKey { struct Value: Sendable { weak var span: Span? } }

    fileprivate struct Interval: Sendable {
        private static let name: StaticString = "span"
        let signposter: OSSignposter
        let state: OSSignpostIntervalState

        static func begin(_ operation: String, on signposter: OSSignposter) -> Self? {
            signposter.isEnabled ? Self(signposter: signposter, state: signposter.beginInterval(name, id: signposter.makeSignpostID(), "\(operation, privacy: .public)")) : nil
        }

        func end() { signposter.endInterval(Self.name, state) }
    }

    final class Span: Tracing.Span {
        private let span: any Tracing.Span
        private let intervals: (points: Interval?, metrics: Interval?)?
        private let ended = Atomic(false)

        fileprivate init(span: any Tracing.Span, intervals: (points: Interval?, metrics: Interval?)? = nil) {
            self.span = span
            self.intervals = intervals
        }

        deinit { finish(releasing: true)?.end() }

        var context: InstrumentationContext {
            var context = span.context
            context[Active.self] = intervals != nil && isRecording ? .init(span: self) : nil
            return context
        }

        var isRecording: Bool { !ended.load(ordering: .acquiring) && span.isRecording }

        var operationName: String {
            get { span.operationName }
            set { span.operationName = newValue }
        }

        var attributes: SpanAttributes {
            get { span.attributes }
            set { span.attributes = newValue }
        }

        func setStatus(_ status: SpanStatus) { span.setStatus(status) }
        func addEvent(_ event: SpanEvent) { span.addEvent(event) }
        func addLink(_ link: SpanLink) { span.addLink(link) }

        func recordError<Instant: TracerInstant>(_ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant) {
            span.recordError(error, attributes: attributes, at: instant())
        }

        func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) { finish()?.end(at: instant()) }

        private func finish(releasing: Bool = false) -> (any Tracing.Span)? {
            switch (ended.exchange(true, ordering: .acquiringAndReleasing), intervals, releasing) {
            case (true, _, _), (false, nil, true): return nil
            case (false, let open, _):
                open?.points?.end()
                open?.metrics?.end()
                return span
            }
        }
    }

    private let signposter: OSSignposter
    private let tracer: any Tracer
    private let capacity: Int
    private let categories = Mutex<[String: OSSignposter]>([:])

    init(signposter: OSSignposter, tracer: any Tracer, capacity: Int) { (self.signposter, self.tracer, self.capacity) = (signposter, tracer, capacity) }

    func startSpan<Instant: TracerInstant>(
        _ operationName: String, context: @autoclosure () -> InstrumentationContext, ofKind kind: SpanKind, at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
    ) -> Span {
        let metrics = categories.withLock { registered -> OSSignposter? in
            switch registered[operationName] {
            case let existing?: return existing
            case nil where registered.count < capacity:
                let admitted = OSSignposter(logHandle: MetricManager.logHandle(category: operationName))
                registered[operationName] = admitted
                return admitted
            case nil: return nil
            }
        }
        let intervals = (points: Interval.begin(operationName, on: signposter), metrics: metrics.flatMap { Interval.begin(operationName, on: $0) })
        return Span(span: tracer.startSpan(operationName, context: context(), ofKind: kind, at: instant(), function: function, file: fileID, line: line), intervals: intervals)
    }

    func activeSpan(identifiedBy context: InstrumentationContext) -> Span? {
        tracer.activeSpan(identifiedBy: context).flatMap { span in
            switch context[Active.self] {
            case let active?: active.span.flatMap { $0.isRecording ? $0 : nil }
            case nil: Span(span: span)
            }
        }
    }

    @available(*, deprecated) func forceFlush() { tracer.forceFlush() }

    func extract<Carrier, Extract: Extractor>(_ carrier: Carrier, into context: inout InstrumentationContext, using extractor: Extract) where Extract.Carrier == Carrier {
        tracer.extract(carrier, into: &context, using: extractor)
    }

    func inject<Carrier, Inject: Injector>(_ context: InstrumentationContext, into carrier: inout Carrier, using injector: Inject) where Inject.Carrier == Carrier {
        tracer.inject(context, into: &carrier, using: injector)
    }
}
