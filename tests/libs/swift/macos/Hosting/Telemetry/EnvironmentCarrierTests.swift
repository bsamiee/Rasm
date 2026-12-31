internal import CustomDump
internal import Hosting
internal import InMemoryTracing
internal import Instrumentation
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct EnvironmentCarrierTests {
    @Test func carriesASpanContextToAChildProcessEnvironmentAndBack() {
        let tracer = InMemoryTracer()
        var sent = InstrumentationContext.topLevel
        sent.inMemorySpanContext = InMemorySpanContext(traceID: "4bf92f3577b34da6", spanID: "00f067aa0ba902b7", parentSpanID: nil)
        var environment: [String: String] = [:]
        tracer.inject(sent, into: &environment, using: EnvironmentCarrier())
        var received = InstrumentationContext.topLevel
        tracer.extract(environment, into: &received, using: EnvironmentCarrier())
        expectNoDifference(environment, ["IN_MEMORY_TRACE_ID": "4bf92f3577b34da6", "IN_MEMORY_SPAN_ID": "00f067aa0ba902b7"])
        expectNoDifference(received.inMemorySpanContext, sent.inMemorySpanContext)
    }

    @Test(arguments: [("traceparent", "TRACEPARENT"), ("x-b3-traceid", "X_B3_TRACEID"), ("2fa", "_2FA"), ("", "_")]) func namesEachKeyAsAVariableAShellAccepts(key: String, variable: String) {
        var environment: [String: String] = [:]
        EnvironmentCarrier().inject("value", forKey: key, into: &environment)
        expectNoDifference(environment, [variable: "value"])
    }
}
