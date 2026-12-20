using System.Collections.Generic;
using System.Diagnostics;
using CsCheck;
using Microsoft.Extensions.Configuration;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Trace;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

[CollectionDefinition(nameof(OpenTelemetryGlobals), DisableParallelization = true)]
public sealed class OpenTelemetryGlobals;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(OpenTelemetryGlobals))]
public sealed class OpenTelemetryTests {

    // --- [CHILD_PROCESSES]

    [Fact]
    public void AnyProgramNameYieldsAPortableTraceParentVariableThatAnotherPassLeavesUnchanged()
        => Gen.String.Sample(static program => {
            string variable = ProcessEnvironment.Key(Some(program), "traceparent");

            Assert.Matches("^(?:[A-Z_][A-Z0-9_]*)?_TRACEPARENT$", variable);
            Assert.Equal(variable, ProcessEnvironment.Key(None, variable));
        });

    [Fact]
    public void AChildReceivesTheCurrentSpanInW3CFormatWithoutAnInheritedTraceStateOrBaggage() {
        TextMapPropagator original = PropagatorScope.Current;
        Baggage previous = Baggage.Current;
        Dictionary<string, string?> variables = new(StringComparer.Ordinal) {
            ["_3D_PLOT_TRACEPARENT"] = "old",
            ["_3D_PLOT_TRACESTATE"] = "vendor=prior",
            ["_3D_PLOT_BAGGAGE"] = "tenant=previous",
            ["OUTPUT_DIR"] = "exports",
        };
        try {
            Sdk.SetDefaultTextMapPropagator(new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]));
            Baggage.Current = default;
            using Activity activity = new("parent");
            activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            _ = activity.Start();
            activity.TraceStateString = null;

            _ = ProcessEnvironment.Inject(variables, Some("3d-plot"));

            Assert.Equal($"00-{activity.TraceId}-{activity.SpanId}-01", variables["_3D_PLOT_TRACEPARENT"]);
            Assert.Null(variables.GetValueOrDefault("_3D_PLOT_TRACESTATE"));
            Assert.Null(variables.GetValueOrDefault("_3D_PLOT_BAGGAGE"));
            Assert.Equal("exports", variables["OUTPUT_DIR"]);
        } finally {
            Baggage.Current = previous;
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }

    [Fact]
    public void AWorkerReadsTheParentsPrefixedTraceAndReplacesItsAmbientBaggage() {
        TextMapPropagator original = PropagatorScope.Current;
        Baggage previous = Baggage.Current;
        const string Parent = "PLOT_TRACEPARENT";
        const string Items = "PLOT_BAGGAGE";
        string? priorParent = Environment.GetEnvironmentVariable(Parent);
        string? priorItems = Environment.GetEnvironmentVariable(Items);
        try {
            Sdk.SetDefaultTextMapPropagator(new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]));
            Baggage.Current = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["stale"] = "previous" });
            ActivityTraceId trace = ActivityTraceId.CreateRandom();
            ActivitySpanId span = ActivitySpanId.CreateRandom();
            Environment.SetEnvironmentVariable(Parent, $"00-{trace}-{span}-01");
            Environment.SetEnvironmentVariable(Items, "tenant=studio");

            ActivityContext extracted = ProcessEnvironment.Extract(Some("plot"));

            Assert.True(extracted.IsRemote);
            Assert.Equal((trace, span, ActivityTraceFlags.Recorded), (extracted.TraceId, extracted.SpanId, extracted.TraceFlags));
            Assert.Equal("studio", Baggage.Current.GetBaggage("tenant"));
            Assert.Null(Baggage.Current.GetBaggage("stale"));
        } finally {
            Environment.SetEnvironmentVariable(Items, priorItems);
            Environment.SetEnvironmentVariable(Parent, priorParent);
            Baggage.Current = previous;
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }

    [Fact]
    public void ReadAndWithinDistinguishAbsentContextAndRestoreAmbientBaggage() {
        Baggage previous = Baggage.Current;
        TextMapPropagator propagator = new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]);
        try {
            Baggage.Current = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["ambient"] = "kept" });
            Dictionary<string, string?> empty = [with(StringComparer.Ordinal)];

            Assert.Equal(None, ProcessEnvironment.Read(Some("plot"), Some<IReadOnlyDictionary<string, string?>>(empty), Some(propagator)));
            (Option<ActivityContext> absentParent, string? ambientInside) = ProcessEnvironment.Within(
                Some("plot"),
                static parent => (parent, Baggage.Current.GetBaggage("ambient")),
                Some<IReadOnlyDictionary<string, string?>>(empty),
                Some(propagator));
            Assert.Equal(None, absentParent);
            Assert.Equal("kept", ambientInside);

            ActivityContext sourceContext = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
            Baggage sourceBaggage = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["job"] = "render" });
            _ = ProcessEnvironment.Inject(empty, Some("plot"), new PropagationContext(sourceContext, sourceBaggage), Some(propagator));

            (Option<ActivityContext> foundParent, string? jobInside, string? ambientMasked) = ProcessEnvironment.Within(
                Some("plot"),
                static parent => (parent, Baggage.Current.GetBaggage("job"), Baggage.Current.GetBaggage("ambient")),
                Some<IReadOnlyDictionary<string, string?>>(empty),
                Some(propagator));

            Assert.Equal(Some(sourceContext.TraceId), foundParent.Map(static context => context.TraceId));
            Assert.Equal("render", jobInside);
            Assert.Null(ambientMasked);
            Assert.Equal("kept", Baggage.Current.GetBaggage("ambient"));
        } finally {
            Baggage.Current = previous;
        }
    }

    [Fact]
    public async Task InheritedPreservesExtractedBaggageAcrossAsyncSuspensionAndRestoresItOnExit() {
        Baggage previous = Baggage.Current;
        TextMapPropagator propagator = new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]);
        try {
            Baggage.Current = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["outer"] = "root" });
            Dictionary<string, string?> carrier = [with(StringComparer.Ordinal)];
            ActivityContext sourceContext = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
            Baggage sourceBaggage = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["worker"] = "tile" });
            _ = ProcessEnvironment.Inject(carrier, Some("plot"), new PropagationContext(sourceContext, sourceBaggage), Some(propagator));

            (Option<ActivityContext> observedParent, string? observedWorker) = await ProcessEnvironment.Inherited(
                Some("plot"),
                static parent => IO.liftAsync(async () => {
                    await Task.Yield();
                    return (parent, Baggage.Current.GetBaggage("worker"));
                }),
                Some<IReadOnlyDictionary<string, string?>>(carrier),
                Some(propagator)).RunAsync(TestContext.Current.CancellationToken);

            Assert.Equal(Some(sourceContext.SpanId), observedParent.Map(static context => context.SpanId));
            Assert.Equal("tile", observedWorker);
            Assert.Equal("root", Baggage.Current.GetBaggage("outer"));
            Assert.Null(Baggage.Current.GetBaggage("worker"));
        } finally {
            Baggage.Current = previous;
        }
    }

    // --- [LIFETIME]

    [Fact]
    public void PropagatorScopeRestoresThePriorPropagatorOnceWithoutClobberingANewerOne() {
        TextMapPropagator initial = PropagatorScope.Current;
        BaggagePropagator first = new();
        TraceContextPropagator second = new();
        try {
            using (PropagatorScope scope = ProcessEnvironment.UsePropagator(first)) {
                Assert.Same(first, scope.Propagator);
                Assert.Same(first, Propagators.DefaultTextMapPropagator);
            }

            Assert.Same(initial, Propagators.DefaultTextMapPropagator);

            PropagatorScope replaced = ProcessEnvironment.UsePropagator(first);
            using (PropagatorScope newer = ProcessEnvironment.UsePropagator(second)) {
                replaced.Dispose();
                Assert.Same(second, Propagators.DefaultTextMapPropagator);
            }

            Assert.Same(initial, Propagators.DefaultTextMapPropagator);
        } finally {
            Sdk.SetDefaultTextMapPropagator(initial);
        }
    }

    // --- [EXPORT]

    [Theory]
    [InlineData("true", "local", false)]
    [InlineData(" false ", "missing, NONE, local", true)]
    [InlineData("false", "missing, local , LOCAL", false)]
    public void TracingUsesTheHostSamplerUntilDisabledOrReconfigured(string disabled, string requested, bool recorded) {
        using ConfigurationManager settings = new() { ["OTEL_SDK_DISABLED"] = disabled, ["OTEL_TRACES_EXPORTER"] = requested };
        using ActivitySource source = new(nameof(TracingUsesTheHostSamplerUntilDisabledOrReconfigured));
        SignalExporter local = new("local", Traces: Some<Action<TracerProviderBuilder>>(static tracing => tracing.SetSampler(new AlwaysOffSampler())));
        using OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => builder.WithTracing(tracing => tracing.AddSource(source.Name).SetSampler(new AlwaysOnSampler()))
            .UseExporters(settings, local));

        using Activity? span = source.StartActivity("publish");

        Assert.NotNull(span);
        Assert.Equal(recorded, span.Recorded);
        Assert.Equal(recorded, span.IsAllDataRequested);
    }

    [Fact]
    public void DisabledSdkKeepsTheConfiguredPropagatorForItsLifetime() {
        TextMapPropagator original = PropagatorScope.Current;
        using ConfigurationManager settings = new() {
            ["OTEL_SDK_DISABLED"] = "true",
            ["OTEL_PROPAGATORS"] = "baggage",
            ["OTEL_TRACES_EXPORTER"] = "local",
        };
        SignalExporter local = new("local", Traces: Some<Action<TracerProviderBuilder>>(static tracing => tracing.SetSampler(new AlwaysOnSampler())));

        ExportPlan plan = Exporters.Plan(settings, local);
        Assert.True(plan.Disabled);
        Assert.Empty(plan.Traces);
        Assert.Empty(plan.Rejections);
        Assert.True(plan.Propagator.Exists(static propagator => propagator is BaggagePropagator));
        using (OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => builder.Apply(plan)))
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);

        Assert.Same(original, Propagators.DefaultTextMapPropagator);
    }

    [Fact]
    public void EnabledPropagatorLivesWithTheSdkAndRestoresOnDisposal() {
        TextMapPropagator original = PropagatorScope.Current;
        using ConfigurationManager settings = new() {
            ["OTEL_SDK_DISABLED"] = "not-a-bool",
            ["OTEL_PROPAGATORS"] = "baggage, bogus",
            ["OTEL_TRACES_EXPORTER"] = "missing",
        };

        ExportPlan plan = Exporters.Plan(settings, Exporters.OtlpExporter);

        Assert.False(plan.Disabled);
        Assert.True(plan.Propagator.Exists(static propagator => propagator is BaggagePropagator));
        Assert.Equal(["OTEL_SDK_DISABLED", "OTEL_PROPAGATORS", "OTEL_TRACES_EXPORTER"], plan.Rejections.Map(static item => item.Setting));
        using (OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => builder.Apply(plan)))
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);

        Assert.Same(original, Propagators.DefaultTextMapPropagator);
    }
}
