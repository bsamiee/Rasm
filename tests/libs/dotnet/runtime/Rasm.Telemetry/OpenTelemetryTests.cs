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
        TextMapPropagator original = Propagators.DefaultTextMapPropagator;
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
        TextMapPropagator original = Propagators.DefaultTextMapPropagator;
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

    // --- [EXPORT]

    [Theory]
    [InlineData("true", "local", false)]
    [InlineData("false", "missing", false)]
    [InlineData("false", "missing, local, LOCAL", true)]
    public void OnlyASupportedEnabledTraceExporterCanRecordASpan(string disabled, string requested, bool recorded) {
        using ConfigurationManager settings = new() { ["OTEL_SDK_DISABLED"] = disabled, ["OTEL_TRACES_EXPORTER"] = requested };
        using ActivitySource source = new(nameof(OnlyASupportedEnabledTraceExporterCanRecordASpan));
        using OpenTelemetrySdk sdk = OpenTelemetrySdk.Create(builder => builder.WithTracing(tracing => tracing.AddSource(source.Name))
            .UseConfiguredExporters(settings, ("local", static tracing => tracing.SetSampler(new AlwaysOnSampler()), null, null)));

        using Activity? span = source.StartActivity("publish");

        Assert.NotNull(span);
        Assert.Equal(recorded, span.Recorded);
        Assert.Equal(recorded, span.IsAllDataRequested);
    }
}
