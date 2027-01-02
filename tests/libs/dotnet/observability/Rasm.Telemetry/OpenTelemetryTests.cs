using System.Collections.Generic;
using System.Diagnostics;
using CsCheck;
using Microsoft.Extensions.Configuration;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Trace;
using Rasm.Testing;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition(nameof(OpenTelemetryGlobals), DisableParallelization = true)]
public sealed class OpenTelemetryGlobals;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(nameof(OpenTelemetryGlobals))]
public sealed class OpenTelemetryTests {
    private readonly TextMapPropagator _propagator = new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]);

    // --- [CHILD_PROCESSES]

    [Fact]
    public void AnyProgramNameYieldsAPortableTraceParentVariableThatAnotherPassLeavesUnchanged()
        => Gen.String.Sample(static program => {
            string variable = TraceEnvironment.Key(Some(program), "traceparent");

            Assert.Matches("^(?:[A-Z_][A-Z0-9_]*)?_TRACEPARENT$", variable);
            Assert.Equal(variable, TraceEnvironment.Key(None, variable));
        });

    [Fact]
    public void AChildReceivesTheCurrentSpanInW3CFormatWithoutAnInheritedTraceStateOrBaggage() {
        Baggage previous = Baggage.Current;
        Dictionary<string, string?> variables = new(StringComparer.Ordinal) {
            ["_3D_PLOT_TRACEPARENT"] = "old",
            ["_3D_PLOT_TRACESTATE"] = "vendor=prior",
            ["_3D_PLOT_BAGGAGE"] = "tenant=previous",
            ["OUTPUT_DIR"] = "exports",
        };
        using PropagatorScope scope = PropagatorScope.Install(_propagator);
        try {
            Baggage.Current = default;
            using Activity activity = new("parent");
            activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            _ = activity.Start();
            activity.TraceStateString = null;

            _ = ProcessEnvironment.Inject(variables, Some("3d-plot"));
            ActivityContext parent = TraceEnvironment.Parent(Some("3d-plot"), Some<IReadOnlyDictionary<string, string?>>(variables)).IfNone(default(ActivityContext));

            Assert.True(parent.IsRemote);
            Assert.Equal((activity.TraceId, activity.SpanId), (parent.TraceId, parent.SpanId));
            Assert.Equal($"00-{activity.TraceId}-{activity.SpanId}-01", variables["_3D_PLOT_TRACEPARENT"]);
            Assert.Null(variables.GetValueOrDefault("_3D_PLOT_TRACESTATE"));
            Assert.Null(variables.GetValueOrDefault("_3D_PLOT_BAGGAGE"));
            Assert.Equal("exports", variables["OUTPUT_DIR"]);
        } finally {
            Baggage.Current = previous;
        }
    }

    [Fact]
    public void AWorkerReadsTheParentsPrefixedTraceAndReplacesItsAmbientBaggage() {
        Baggage previous = Baggage.Current;
        const string Parent = "PLOT_TRACEPARENT";
        const string Items = "PLOT_BAGGAGE";
        string? priorParent = Environment.GetEnvironmentVariable(Parent);
        string? priorItems = Environment.GetEnvironmentVariable(Items);
        using PropagatorScope scope = PropagatorScope.Install(_propagator);
        try {
            Baggage.Current = Baggage.Create(new(StringComparer.Ordinal) { ["stale"] = "previous" });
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
        }
    }

    [Fact]
    public void ReadAndWithinDistinguishAbsentContextAndRestoreAmbientBaggage() {
        Baggage previous = Baggage.Current;
        try {
            Baggage.Current = Baggage.Create(new(StringComparer.Ordinal) { ["ambient"] = "kept" });
            Dictionary<string, string?> empty = [with(StringComparer.Ordinal)];

            Assert.Equal(None, ProcessEnvironment.Read(Some("plot"), Some<IReadOnlyDictionary<string, string?>>(empty), Some(_propagator)));
            (Option<ActivityContext> absentParent, string? ambientInside) = ProcessEnvironment.Within(
                Some("plot"),
                static parent => (parent, Baggage.Current.GetBaggage("ambient")),
                Some<IReadOnlyDictionary<string, string?>>(empty),
                Some(_propagator));
            Assert.Equal(None, absentParent);
            Assert.Equal("kept", ambientInside);

            ActivityContext sourceContext = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
            Baggage sourceBaggage = Baggage.Create(new(StringComparer.Ordinal) { ["job"] = "render" });
            _ = ProcessEnvironment.Inject(empty, Some("plot"), new PropagationContext(sourceContext, sourceBaggage), Some(_propagator));

            (Option<ActivityContext> foundParent, string? jobInside, string? ambientMasked) = ProcessEnvironment.Within(
                Some("plot"),
                static parent => (parent, Baggage.Current.GetBaggage("job"), Baggage.Current.GetBaggage("ambient")),
                Some<IReadOnlyDictionary<string, string?>>(empty),
                Some(_propagator));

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
        try {
            Baggage.Current = Baggage.Create(new(StringComparer.Ordinal) { ["outer"] = "root" });
            Dictionary<string, string?> carrier = [with(StringComparer.Ordinal)];
            ActivityContext sourceContext = new(ActivityTraceId.CreateRandom(), ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded);
            Baggage sourceBaggage = Baggage.Create(new(StringComparer.Ordinal) { ["worker"] = "tile" });
            _ = ProcessEnvironment.Inject(carrier, Some("plot"), new PropagationContext(sourceContext, sourceBaggage), Some(_propagator));

            TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
            TaskCompletionSource resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Task<(Option<ActivityContext>, PropagationContext)> pending = ProcessEnvironment.Inherited(
                Some("plot"),
                parent => IO.liftAsync(async env => {
                    entered.SetResult();
                    await resume.Task.WaitAsync(env.Token);
                    return (parent, ProcessEnvironment.Current);
                }),
                Some<IReadOnlyDictionary<string, string?>>(carrier),
                Some(_propagator)).RunTestAsync().AsTask();
            _ = await Task.WhenAny(entered.Task, pending);
            Baggage outside = Baggage.Current;
            resume.SetResult();
            (Option<ActivityContext> observedParent, PropagationContext inside) = await pending;

            Assert.Equal(Some(sourceContext.SpanId), observedParent.Map(static context => context.SpanId));
            Assert.Equal(sourceContext.SpanId, inside.ActivityContext.SpanId);
            Assert.Equal("tile", inside.Baggage.GetBaggage("worker"));
            Assert.Null(inside.Baggage.GetBaggage("outer"));
            Assert.Equal("root", outside.GetBaggage("outer"));
            Assert.Null(outside.GetBaggage("worker"));
            Assert.Equal("root", Baggage.Current.GetBaggage("outer"));
            Assert.Null(Baggage.Current.GetBaggage("worker"));
        } finally {
            Baggage.Current = previous;
        }
    }

    // --- [SDK]

    [Fact]
    public void PropagatorScopeRestoresThePriorPropagatorOnceWithoutClobberingANewerOne() {
        TextMapPropagator initial = PropagatorScope.Current;
        BaggagePropagator first = new();
        TraceContextPropagator second = new();
        try {
            using (PropagatorScope scope = PropagatorScope.Install(first)) {
                Assert.Same(first, scope.Propagator);
                Assert.Same(first, Propagators.DefaultTextMapPropagator);
            }

            Assert.Same(initial, Propagators.DefaultTextMapPropagator);

            PropagatorScope replaced = PropagatorScope.Install(first);
            using (PropagatorScope newer = PropagatorScope.Install(second)) {
                replaced.Dispose();
                Assert.Same(second, Propagators.DefaultTextMapPropagator);
            }

            Assert.Same(initial, Propagators.DefaultTextMapPropagator);
        } finally {
            Sdk.SetDefaultTextMapPropagator(initial);
        }
    }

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

    public static TheoryData<string, string, string, SignalExporter, bool, string[]> PropagationSettings
        => new() {
            { "true", "baggage", "local", new SignalExporter("local", Traces: Some<Action<TracerProviderBuilder>>(static tracing => tracing.SetSampler(new AlwaysOnSampler()))), true, [] },
            { "not-a-bool", "baggage, bogus", "missing", Exporters.OtlpExporter, false, ["OTEL_SDK_DISABLED", "OTEL_PROPAGATORS", "OTEL_TRACES_EXPORTER"] },
        };

    [Theory]
    [MemberData(nameof(PropagationSettings), DisableDiscoveryEnumeration = true)]
    public void TheConfiguredPropagatorLivesWithTheSdkAndRestoresOnDisposal(
        string disable, string propagators, string traces, SignalExporter exporter, bool disabled, string[] rejected) {
        TextMapPropagator original = PropagatorScope.Current;
        using ConfigurationManager settings = new() {
            ["OTEL_SDK_DISABLED"] = disable,
            ["OTEL_PROPAGATORS"] = propagators,
            ["OTEL_TRACES_EXPORTER"] = traces,
        };

        ExportPlan plan = Exporters.Plan(settings, exporter);

        Assert.Equal(disabled, plan.Disabled);
        Assert.Empty(plan.Traces);
        Assert.Equal(rejected, plan.Rejections.Map(static item => item.Setting), StringComparer.Ordinal);
        Assert.True(plan.Propagator.Exists(static propagator => propagator is BaggagePropagator));
        using (OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => builder.Apply(plan)))
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);

        Assert.Same(original, Propagators.DefaultTextMapPropagator);
    }
}
