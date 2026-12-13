using System.Collections.Generic;
using System.Diagnostics;
using CsCheck;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Xunit;

namespace Rasm.Telemetry.Tests;

// --- [TYPES] ---------------------------------------------------------------------------

[CollectionDefinition(nameof(OpenTelemetryGlobals), DisableParallelization = true)]
public sealed class OpenTelemetryGlobals;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(nameof(OpenTelemetryGlobals))]
public sealed class OpenTelemetryTests {

    // --- [PROCESS_ENVIRONMENT_KEYS]

    [Theory]
    [InlineData(null, "", "_")]
    [InlineData(null, "LOG_LEVEL", "LOG_LEVEL")]
    [InlineData(null, "traceparent", "TRACEPARENT")]
    [InlineData(null, "9lives", "_9LIVES")]
    [InlineData("darkroom", "log-level", "DARKROOM_LOG_LEVEL")]
    [InlineData("3d-app", "a.b/c", "_3D_APP_A_B_C")]
    [InlineData("app", "café", "APP_CAF_")]
    public void ProcessEnvironmentKeyNormalizesIdentifiers(string? program, string name, string expected)
        => Assert.Equal(expected, ProcessEnvironment.Key(Optional(program), name));

    [Fact]
    public void ProcessEnvironmentKeyAlwaysProducesValidShellVariableName()
        => Gen.String.Select(Gen.String).Sample(static (program, name) => {
            string key = ProcessEnvironment.Key(program.Length is 0 ? None : Some(program), name);
            Assert.NotEmpty(key);
            Assert.False(char.IsAsciiDigit(key[0]));
            Assert.All(key, static ch => Assert.True(char.IsAsciiLetterUpper(ch) || char.IsAsciiDigit(ch) || ch == '_'));
        });

    // --- [PROPAGATION]

    [Fact]
    public void InjectAndExtractRoundTripActiveSpanAndBaggage() {
        TextMapPropagator original = Propagators.DefaultTextMapPropagator;
        Baggage previousBaggage = Baggage.Current;
        Dictionary<string, string?> injected = [with(StringComparer.Ordinal)];
        Set<string> keys = Set("PROBE_TRACEPARENT", "PROBE_BAGGAGE");
        Seq<(string Key, string? Prior)> saved = keys.ToSeq().Map(static key => (key, Environment.GetEnvironmentVariable(key))).Strict();
        try
        {
            Sdk.SetDefaultTextMapPropagator(new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]));
            using Activity active = new("parent");
            _ = active.SetIdFormat(ActivityIdFormat.W3C);
            active.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            _ = active.Start();
            Baggage.Current = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["tenant"] = "studio" });

            _ = ProcessEnvironment.Inject(injected, Some("probe"));
            Assert.Equal(keys, toSet(injected.Keys));
            toSeq(injected).Iter(static entry => Environment.SetEnvironmentVariable(entry.Key, entry.Value));
            Baggage.Current = default;

            ActivityContext extracted = ProcessEnvironment.Extract(Some("probe"));
            Assert.Equal(active.TraceId, extracted.TraceId);
            Assert.Equal(active.SpanId, extracted.SpanId);
            Assert.Equal(ActivityTraceFlags.Recorded, extracted.TraceFlags);
            Assert.Equal("studio", Baggage.Current.GetBaggage("tenant"));
        } finally
        {
            saved.Iter(static entry => Environment.SetEnvironmentVariable(entry.Key, entry.Prior));
            Baggage.Current = previousBaggage;
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }

    // --- [EXPORTERS]

    [Fact]
    public void UseConfiguredExportersHandlesDisabledUnknownPartialAndAlwaysOffFallback() {
        TextMapPropagator original = Propagators.DefaultTextMapPropagator;
        try
        {
            var initial = new { Traces = 0, Metrics = 0, Logs = 0, Resources = 0 };
            var wiring = Atom(initial);
            HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter> exporters = HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter>(
                ("probe", new SignalExporter(
                    Some<Action<TracerProviderBuilder>>(_ => wiring.Swap(static row => row with { Traces = row.Traces + 1 })),
                    Some<Action<MeterProviderBuilder>>(_ => wiring.Swap(static row => row with { Metrics = row.Metrics + 1 })),
                    Some<Action<LoggerProviderBuilder>>(_ => wiring.Swap(static row => row with { Logs = row.Logs + 1 })))),
                ("metrics-only", new SignalExporter(None, Some<Action<MeterProviderBuilder>>(_ => wiring.Swap(static row => row with { Metrics = row.Metrics + 1 })), None)));

            IConfiguration disabledConfig = FoldersTests.Configuration([
                ("OTEL_SDK_DISABLED", "true"),
                ("OTEL_TRACES_EXPORTER", "probe"),
                ("OTEL_PROPAGATORS", "tracecontext"),
            ]);
            string sourceName = $"Rasm.Telemetry.Tests.Disabled.{Guid.NewGuid():N}";
            using (OpenTelemetrySdk disabledSdk = OpenTelemetrySdk.Create(sdk => sdk.WithTracing(tracing => tracing.AddSource(sourceName))
                .UseConfiguredExporters(disabledConfig, exporters, _ => wiring.Swap(static row => row with { Resources = row.Resources + 1 }))))
            {
                Assert.Equal(initial, wiring.Value);
                Assert.IsType<TraceContextPropagator>(Propagators.DefaultTextMapPropagator);
                Assert.NotNull(disabledSdk.TracerProvider);

                using ActivitySource source = new(sourceName);
                using Activity? sampled = source.StartActivity("suppressed");
                Assert.NotNull(sampled);
                Assert.False(sampled.Recorded);
                Assert.False(sampled.IsAllDataRequested);
            }

            IConfiguration partialConfig = FoldersTests.Configuration([
                ("OTEL_SDK_DISABLED", "maybe"),
                ("OTEL_PROPAGATORS", "baggage, bogus"),
                ("OTEL_TRACES_EXPORTER", "probe, missing, none"),
                ("OTEL_METRICS_EXPORTER", "none"),
                ("OTEL_LOGS_EXPORTER", "metrics-only"),
            ]);
            using OpenTelemetrySdk partialSdk = OpenTelemetrySdk.Create(sdk => {
                sdk.WithTracing(tracing => tracing.AddSource(sourceName))
                    .UseConfiguredExporters(partialConfig, exporters, _ => wiring.Swap(static row => row with { Resources = row.Resources + 1 }));
                Assert.Equal(
                    [("OTEL_LOGS_EXPORTER", "metrics-only"), ("OTEL_PROPAGATORS", "bogus"), ("OTEL_SDK_DISABLED", "maybe"), ("OTEL_TRACES_EXPORTER", "missing")],
                    sdk.Services.Select(static descriptor => descriptor.ImplementationInstance).OfType<SettingRejection>()
                        .OrderBy(static rejection => rejection.Setting, StringComparer.Ordinal).Select(static rejection => (rejection.Setting, rejection.Value)));
            });
            Assert.NotNull(partialSdk.TracerProvider);
            using ActivitySource exported = new(sourceName);
            using Activity? recorded = exported.StartActivity("exported");
            Assert.NotNull(recorded);
            Assert.True(recorded.Recorded);
            Assert.True(recorded.IsAllDataRequested);
            Assert.Equal(initial with { Traces = 1, Resources = 1 }, wiring.Value);
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);
        } finally
        {
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }
}
