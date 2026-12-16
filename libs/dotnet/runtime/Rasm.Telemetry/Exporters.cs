using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Exporters {

    // --- [SIGNALS]

    public static (string Name, Action<TracerProviderBuilder> Traces, Action<MeterProviderBuilder> Metrics, Action<LoggerProviderBuilder> Logs) Otlp { get; } = (
        "otlp", static tracing => tracing.AddOtlpExporter(), static metrics => metrics.AddOtlpExporter(), static logging => logging.AddOtlpExporter());

    extension(IOpenTelemetryBuilder builder) {
        public IOpenTelemetryBuilder UseConfiguredExporters(
            IConfiguration configuration,
            params ReadOnlySpan<(string Name, Action<TracerProviderBuilder>? Traces, Action<MeterProviderBuilder>? Metrics, Action<LoggerProviderBuilder>? Logs)> exporters) {
            const string Disabled = "OTEL_SDK_DISABLED";
            IServiceCollection services = builder.Services;
            Option<string> requested = Optional(configuration[Disabled]).Filter(static text => !string.IsNullOrWhiteSpace(text));
            Option<bool> parsedDisable = requested.Bind(parseBool);
            requested.Filter(_ => parsedDisable.IsNone).Iter(text => services.AddSingleton(new SettingRejection(Disabled, text, "true, false")));
            bool disabled = parsedDisable.Exists(identity);

            Seq<Option<TextMapPropagator>> propagation = Selected("OTEL_PROPAGATORS", Propagation);
            propagation.Head.Iter(_ => Sdk.SetDefaultTextMapPropagator(new CompositeTextMapPropagator(propagation.Somes())));

            Seq<(string Name, Action<TracerProviderBuilder>? Traces, Action<MeterProviderBuilder>? Metrics, Action<LoggerProviderBuilder>? Logs)> available = [.. exporters];
            Seq<Action<TracerProviderBuilder>> traces = Signals("OTEL_TRACES_EXPORTER", available.Map(static item => (item.Name, item.Traces)));
            Seq<Action<MeterProviderBuilder>> metrics = Signals("OTEL_METRICS_EXPORTER", available.Map(static item => (item.Name, item.Metrics)));
            Seq<Action<LoggerProviderBuilder>> logs = Signals("OTEL_LOGS_EXPORTER", available.Map(static item => (item.Name, item.Logs)));
            traces.Head.Iter(_ => services.AddLogging(static logging => logging.AddTraceBasedSampler()));
            bool combined = traces.Exists(static held => held == Otlp.Traces)
                && metrics.Exists(static held => held == Otlp.Metrics) && logs.Exists(static held => held == Otlp.Logs);
            IOpenTelemetryBuilder sdk = combined ? builder.UseOtlpExporter()
                : traces.IsEmpty ? builder.WithTracing(static provider => provider.SetSampler(new AlwaysOffSampler()))
                : builder;
            IOpenTelemetryBuilder tracing = Apply(sdk, traces, Otlp.Traces, static (target, add) => target.WithTracing(add));
            IOpenTelemetryBuilder metering = Apply(tracing, metrics, Otlp.Metrics, static (target, add) => target.WithMetrics(add));
            return Apply(metering, logs, Otlp.Logs, static (target, add) => target.WithLogging(add));

            IOpenTelemetryBuilder Apply<T>(
                IOpenTelemetryBuilder target, Seq<Action<T>> selected, Action<T> otlp, Func<IOpenTelemetryBuilder, Action<T>, IOpenTelemetryBuilder> register)
                => selected.Filter(apply => !combined || apply != otlp).Fold(target, register);

            Seq<Action<T>> Signals<T>(string variable, Seq<(string Name, Action<T>? Configure)> candidates)
                => disabled ? [] : Selected(variable, HashMap<EqStringOrdinalIgnoreCase, string, Option<Action<T>>>()
                    .AddOrUpdateRange(candidates.Choose(static item => Optional(item.Configure).Map(apply => (item.Name, Some(apply)))))
                    .AddOrUpdate(NoExporter, None)).Somes();

            Seq<T> Selected<T>(string variable, HashMap<EqStringOrdinalIgnoreCase, string, T> choices) {
                Seq<(string Name, Option<T> Found)> parsed = Optional(configuration[variable]).ToSeq()
                    .Bind(static text => toSeq(text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct(StringComparer.OrdinalIgnoreCase)))
                    .Map(name => (name, choices.Find(name))).Strict();
                parsed.Filter(static item => item.Found.IsNone).Iter(item => services.AddSingleton(new SettingRejection(variable, item.Name, string.Join(", ", choices.Keys))));
                return parsed.Choose(static item => item.Found).Strict();
            }
        }
    }

    // --- [PROPAGATION]

    private const string NoExporter = "none";

    internal static HashMap<EqStringOrdinalIgnoreCase, string, Option<TextMapPropagator>> Propagation { get; } =
        HashMap<EqStringOrdinalIgnoreCase, string, Option<TextMapPropagator>>(
            ("tracecontext", Some<TextMapPropagator>(new TraceContextPropagator())),
            ("baggage", Some<TextMapPropagator>(new BaggagePropagator())),
            (NoExporter, None));
}
