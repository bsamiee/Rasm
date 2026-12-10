using System.Collections.Generic;
using System.Diagnostics;
using CsCheck;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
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
        if (program is null && string.Equals(name, expected, StringComparison.Ordinal)) Assert.Same(name, key);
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

            foreach (KeyValuePair<string, string?> entry in injected)
                Environment.SetEnvironmentVariable(entry.Key, entry.Value);
            Baggage.Current = default;

            ActivityContext extracted = ProcessEnvironment.Extract(Some("probe"));
            Assert.Equal(active.TraceId, extracted.TraceId);
            Assert.Equal(active.SpanId, extracted.SpanId);
            Assert.Equal(ActivityTraceFlags.Recorded, extracted.TraceFlags);
            Assert.Equal("studio", Baggage.Current.GetBaggage("tenant"));
        } finally {
            foreach (string key in injected.Keys) Environment.SetEnvironmentVariable(key, value: null);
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

            IConfiguration disabledConfig = BuildConfig([
                ("OTEL_SDK_DISABLED", "true"),
                ("OTEL_TRACES_EXPORTER", "probe"),
                ("OTEL_PROPAGATORS", "tracecontext"),
            ]);
            using (OpenTelemetrySdk disabledSdk = OpenTelemetrySdk.Create(sdk => sdk.UseConfiguredExporters(disabledConfig, exporters, _ => resourceConfigured++))) {
                Assert.Equal(0, tracesWired);
                Assert.Equal(0, resourceConfigured);
                Assert.IsType<TraceContextPropagator>(Propagators.DefaultTextMapPropagator);
                Assert.NotNull(disabledSdk.TracerProvider);

                string sourceName = $"Rasm.Telemetry.Tests.Disabled.{Guid.NewGuid():N}";
                using ActivitySource source = new(sourceName);
                using Activity? sampled = source.StartActivity("suppressed");
                Assert.Null(sampled);
            }

            IConfiguration partialConfig = BuildConfig([
                ("OTEL_SDK_DISABLED", "maybe"),
                ("OTEL_PROPAGATORS", "baggage, bogus"),
                ("OTEL_TRACES_EXPORTER", "probe, missing, none"),
                ("OTEL_METRICS_EXPORTER", "none"),
                ("OTEL_LOGS_EXPORTER", "metrics-only"),
            ]);
            List<SettingRejection> captured = [];
            using (OpenTelemetrySdk partialSdk = OpenTelemetrySdk.Create(sdk => {
                _ = sdk.UseConfiguredExporters(partialConfig, exporters, _ => resourceConfigured++);
                foreach (ServiceDescriptor descriptor in sdk.Services)
                    if (descriptor.ImplementationInstance is SettingRejection rejection) captured.Add(rejection);
            })) {
                Assert.NotNull(partialSdk.TracerProvider);
            }

            Assert.Equal(1, tracesWired);
            Assert.Equal(0, metricsWired);
            Assert.Equal(0, logsWired);
            Assert.Equal(1, resourceConfigured);
            Assert.IsType<BaggagePropagator>(Propagators.DefaultTextMapPropagator);

            Seq<SettingRejection> rejections = toSeq(captured).Strict();
            Assert.Equal(
                Set(("OTEL_SDK_DISABLED", "maybe"), ("OTEL_PROPAGATORS", "bogus"), ("OTEL_TRACES_EXPORTER", "missing"), ("OTEL_LOGS_EXPORTER", "metrics-only")),
                toSet(rejections.Map(static r => (r.Setting, r.Value))));
        } finally {
            Sdk.SetDefaultTextMapPropagator(original);
        }
    }

    // --- [CONFIGURATION]

    private static IConfiguration BuildConfig(Seq<(string Key, string? Value)> values) =>
        new ConfigurationBuilder().AddInMemoryCollection(values.Map(static pair => new KeyValuePair<string, string?>(pair.Key, pair.Value))).Build();
}
