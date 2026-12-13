internal import Instrumentation
internal import Tracing

internal import class os.OSSignpostIntervalState
internal import struct os.OSSignposter

// --- [SERVICES] ------------------------------------------------------------------------

struct SignpostTracer: Tracer {
    // --- [SPANS]

    struct Span: Tracing.Span {
        let name: StaticString
        let span: any Tracing.Span
        let signposter: OSSignposter
        let interval: OSSignpostIntervalState

        var context: InstrumentationContext { span.context }
        var isRecording: Bool { span.isRecording }
        var operationName: String {
            get { span.operationName }
            nonmutating set { span.operationName = newValue }
        }
        var attributes: SpanAttributes {
            get { span.attributes }
            nonmutating set { span.attributes = newValue }
        }

        func setStatus(_ status: SpanStatus) { span.setStatus(status) }
        func addEvent(_ event: SpanEvent) { span.addEvent(event) }
        func addLink(_ link: SpanLink) { span.addLink(link) }

        func recordError<Instant: TracerInstant>(_ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant) {
            span.recordError(error, attributes: attributes, at: instant())
        }

        func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
            signposter.endInterval(name, interval)
            span.end(at: instant())
        }
    }

    let signposter: OSSignposter
    let tracer: any Tracer
    let intervalName: StaticString

    init(signposter: OSSignposter, tracer: any Tracer, intervalName: StaticString = "span") {
        self.signposter = signposter
        self.tracer = tracer
        self.intervalName = intervalName
    }

    func startSpan<Instant: TracerInstant>(
        _ operationName: String, context: @autoclosure () -> InstrumentationContext, ofKind kind: SpanKind, at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
    ) -> Span {
        let interval = signposter.beginInterval(intervalName, id: signposter.makeSignpostID(), "\(operationName, privacy: .public)")
        let span = tracer.startSpan(operationName, context: context(), ofKind: kind, at: instant(), function: function, file: fileID, line: line)
        return Span(name: intervalName, span: span, signposter: signposter, interval: interval)
    }

    @available(*, deprecated) func forceFlush() { tracer.forceFlush() }

    // --- [PROPAGATION]

    func extract<Carrier, Extract: Extractor>(_ carrier: Carrier, into context: inout InstrumentationContext, using extractor: Extract) where Extract.Carrier == Carrier {
        tracer.extract(carrier, into: &context, using: extractor)
    }

    func inject<Carrier, Inject: Injector>(_ context: InstrumentationContext, into carrier: inout Carrier, using injector: Inject) where Inject.Carrier == Carrier {
        tracer.inject(context, into: &carrier, using: injector)
    }
}
