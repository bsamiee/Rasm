internal import Containers
internal import Instrumentation
internal import MetricKit
internal import Synchronization
internal import Tracing

internal import class os.OSSignpostIntervalState
internal import struct os.OSSignposter

// --- [TYPES] ---------------------------------------------------------------------------

final class SignpostTracer: Tracer {
    final class Span: Tracing.Span {
        private let ended = Atomic(false)
        let span: any Tracing.Span
        let intervals: (points: (signposter: OSSignposter, state: OSSignpostIntervalState), metrics: (signposter: OSSignposter, state: OSSignpostIntervalState))?

        init(span: any Tracing.Span, intervals: ((OSSignposter, OSSignpostIntervalState), (OSSignposter, OSSignpostIntervalState))?) { (self.span, self.intervals) = (span, intervals) }

        var context: InstrumentationContext { span.context }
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

        func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
            let active = ended.exchange(true, ordering: .acquiringAndReleasing) ? nil : span
            switch intervals {
            case (let points, let metrics)? where active != nil:
                points.signposter.endInterval("span", points.state)
                metrics.signposter.endInterval("span", metrics.state)
            default: break
            }
            active?.end(at: instant())
        }
    }

    private let signposter: OSSignposter
    private let tracer: any Tracer
    private let reported: Mutex<BoundedCache<String, OSSignposter>>

    init(signposter: OSSignposter, tracer: any Tracer, capacity: Int) {
        (self.signposter, self.tracer) = (signposter, tracer)
        reported = Mutex(BoundedCache(capacity: capacity))
    }

    func startSpan<Instant: TracerInstant>(
        _ operationName: String, context: @autoclosure () -> InstrumentationContext, ofKind kind: SpanKind, at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
    ) -> Span {
        let metrics = reported.value(forKey: operationName) { OSSignposter(logHandle: MetricManager.logHandle(category: operationName)) }
        func begin(_ signposter: OSSignposter) -> (signposter: OSSignposter, state: OSSignpostIntervalState) {
            (signposter: signposter, state: signposter.beginInterval("span", id: signposter.makeSignpostID(), "\(operationName, privacy: .public)"))
        }
        let intervals = (begin(signposter), begin(metrics))
        return Span(span: tracer.startSpan(operationName, context: context(), ofKind: kind, at: instant(), function: function, file: fileID, line: line), intervals: intervals)
    }

    func activeSpan(identifiedBy context: InstrumentationContext) -> Span? { tracer.activeSpan(identifiedBy: context).map { span in Span(span: span, intervals: nil) } }

    @available(*, deprecated) func forceFlush() { tracer.forceFlush() }

    func extract<Carrier, Extract: Extractor>(_ carrier: Carrier, into context: inout InstrumentationContext, using extractor: Extract) where Extract.Carrier == Carrier {
        tracer.extract(carrier, into: &context, using: extractor)
    }

    func inject<Carrier, Inject: Injector>(_ context: InstrumentationContext, into carrier: inout Carrier, using injector: Inject) where Inject.Carrier == Carrier {
        tracer.inject(context, into: &carrier, using: injector)
    }
}
