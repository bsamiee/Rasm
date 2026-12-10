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
    public void ProcessEnvironmentKeyNormalizesIdentifiersAndPreservesFastPath(string? program, string name, string expected) {
        string key = ProcessEnvironment.Key(Optional(program), name);
        Assert.Equal(expected, key);
        Assert.Equal(program is null && string.Equals(name, expected, StringComparison.Ordinal), ReferenceEquals(name, key));
    }

    [Fact]
    public void ProcessEnvironmentKeyAlwaysProducesValidShellVariableName() =>
        Gen.String.Select(Gen.String).Sample(static (program, name) => {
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
        Seq<(string Key, string? Prior)> saved = [];
        try {
            Sdk.SetDefaultTextMapPropagator(new CompositeTextMapPropagator([new TraceContextPropagator(), new BaggagePropagator()]));
            using Activity active = new("parent");
            _ = active.SetIdFormat(ActivityIdFormat.W3C);
            active.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            _ = active.Start();
            Baggage.Current = Baggage.Create(new Dictionary<string, string>(StringComparer.Ordinal) { ["tenant"] = "studio" });

            _ = ProcessEnvironment.Inject(injected, Some("probe"));
            Assert.True(injected.ContainsKey("PROBE_TRACEPARENT"));
            Assert.True(injected.ContainsKey("PROBE_BAGGAGE"));

            saved = toSeq(injected.Keys).Map(static key => (key, Environment.GetEnvironmentVariable(key))).Strict();
            toSeq(injected).Iter(static entry => Environment.SetEnvironmentVariable(entry.Key, entry.Value));
            Baggage.Current = default;

            ActivityContext extracted = ProcessEnvironment.Extract(Some("probe"));
            Assert.Equal(active.TraceId, extracted.TraceId);
            Assert.Equal(active.SpanId, extracted.SpanId);
            Assert.Equal(ActivityTraceFlags.Recorded, extracted.TraceFlags);
            Assert.Equal("studio", Baggage.Current.GetBaggage("tenant"));
        } finally {
            saved.Iter(static entry => Environment.SetEnvironmentVariable(entry.Key, entry.Prior));
            Baggage.Current = previousBaggage;
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }

    // --- [EXPORTERS]

    [Fact]
    public void UseConfiguredExportersHandlesDisabledUnknownPartialAndAlwaysOffFallback() {
        TextMapPropagator original = Propagators.DefaultTextMapPropagator;
        try {
            int tracesWired = 0;
            int metricsWired = 0;
            int logsWired = 0;
            int resourceConfigured = 0;
            HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter> exporters = HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter>(
                ("probe", new SignalExporter(
                    Some<Action<TracerProviderBuilder>>(_ => tracesWired++),
                    Some<Action<MeterProviderBuilder>>(_ => metricsWired++),
                    Some<Action<LoggerProviderBuilder>>(_ => logsWired++))),
                ("metrics-only", new SignalExporter(None, Some<Action<MeterProviderBuilder>>(_ => metricsWired++), None)));

            IConfiguration disabledConfig = FoldersTests.Configuration([
                ("OTEL_SDK_DISABLED", "true"),
                ("OTEL_TRACES_EXPORTER", "probe"),
                ("OTEL_PROPAGATORS", "tracecontext"),
            ]);
            string sourceName = $"Rasm.Telemetry.Tests.Disabled.{Guid.NewGuid():N}";
            using (OpenTelemetrySdk disabledSdk = OpenTelemetrySdk.Create(sdk => {
                _ = sdk.WithTracing(tracing => tracing.AddSource(sourceName));
                _ = sdk.UseConfiguredExporters(disabledConfig, exporters, _ => resourceConfigured++);
            })) {
                Assert.Equal(0, tracesWired);
                Assert.Equal(0, resourceConfigured);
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
            Seq<SettingRejection> rejections = [];
            using (OpenTelemetrySdk partialSdk = OpenTelemetrySdk.Create(sdk => {
                _ = sdk.WithTracing(tracing => tracing.AddSource(sourceName));
                _ = sdk.UseConfiguredExporters(partialConfig, exporters, _ => resourceConfigured++);
                rejections = toSeq(sdk.Services).Choose(static descriptor => descriptor.ImplementationInstance is SettingRejection rejection ? Some(rejection) : None).Strict();
            })) {
                Assert.NotNull(partialSdk.TracerProvider);
                using ActivitySource source = new(sourceName);
                using Activity? recorded = source.StartActivity("exported");
                Assert.NotNull(recorded);
                Assert.True(recorded.Recorded);
                Assert.True(recorded.IsAllDataRequested);
            }

            Assert.Equal(1, tracesWired);
            Assert.Equal(0, metricsWired);
            Assert.Equal(0, logsWired);
            Assert.Equal(1, resourceConfigured);
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);

            Assert.Equal(
                Set(("OTEL_SDK_DISABLED", "maybe"), ("OTEL_PROPAGATORS", "bogus"), ("OTEL_TRACES_EXPORTER", "missing"), ("OTEL_LOGS_EXPORTER", "metrics-only")),
                toSet(rejections.Map(static r => (r.Setting, r.Value))));
        } finally {
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }
}
