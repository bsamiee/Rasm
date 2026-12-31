using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Rasm.Telemetry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SignalExporter(
    string Name,
    Option<Action<TracerProviderBuilder>> Traces = default,
    Option<Action<MeterProviderBuilder>> Metrics = default,
    Option<Action<LoggerProviderBuilder>> Logs = default);

public sealed record ExportPlan(
    bool Disabled,
    Option<TextMapPropagator> Propagator,
    Seq<Action<TracerProviderBuilder>> Traces,
    Seq<Action<MeterProviderBuilder>> Metrics,
    Seq<Action<LoggerProviderBuilder>> Logs,
    Seq<SettingRejection> Rejections);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Exporters {
    public static SignalExporter OtlpExporter { get; } = new("otlp",
        Some<Action<TracerProviderBuilder>>(static tracing => tracing.AddOtlpExporter()),
        Some<Action<MeterProviderBuilder>>(static metrics => metrics.AddOtlpExporter()),
        Some<Action<LoggerProviderBuilder>>(static logging => logging.AddOtlpExporter()));

    public static ExportPlan Plan(IConfiguration configuration, params ReadOnlySpan<SignalExporter> exporters) {
        (Option<bool> disable, Option<SettingRejection> disabledError) = SettingRejection.Decode(configuration, "OTEL_SDK_DISABLED", "true, false",
            static text => string.IsNullOrWhiteSpace(text) ? false : parseBool(text));
        bool disabled = disable.IfNone(noneValue: false);
        (Seq<TextMapPropagator> propagators, Seq<SettingRejection> propagationRejections) =
            Select(configuration, "OTEL_PROPAGATORS", static () => ProcessEnvironment.PropagatorCatalog);
        Option<TextMapPropagator> propagator = propagators switch {
            [] => None,
            [var single] => Some(single),
            var multiple => Some<TextMapPropagator>(new CompositeTextMapPropagator(multiple)),
        };
        Seq<SettingRejection> rejections = disabledError.ToSeq() + propagationRejections;
        if (disabled)
            return new(disabled, propagator, [], [], [], rejections.Strict());

        Seq<SignalExporter> available = [.. exporters];
        Option<string> otlp = available.Find(static exporter => exporter == OtlpExporter).Map(static exporter => exporter.Name);
        bool endpoint = Stated(configuration, "OTEL_EXPORTER_OTLP_ENDPOINT").IsSome;
        (Seq<Action<TracerProviderBuilder>> traces, Seq<SettingRejection> traceRejections) = Read("TRACES", static item => item.Traces);
        (Seq<Action<MeterProviderBuilder>> metrics, Seq<SettingRejection> metricRejections) = Read("METRICS", static item => item.Metrics);
        (Seq<Action<LoggerProviderBuilder>> logs, Seq<SettingRejection> logRejections) = Read("LOGS", static item => item.Logs);
        return new(disabled, propagator, traces, metrics, logs, (rejections + traceRejections + metricRejections + logRejections).Strict());

        (Seq<Action<T>> Chosen, Seq<SettingRejection> Rejected) Read<T>(string signal, Func<SignalExporter, Option<Action<T>>> registration) {
            Option<string> unset = otlp.Filter(_ => endpoint || Stated(configuration, $"OTEL_EXPORTER_OTLP_{signal}_ENDPOINT").IsSome);
            (Seq<Option<Action<T>>> selected, Seq<SettingRejection> rejected) = Select(configuration, $"OTEL_{signal}_EXPORTER",
                () => HashMap<EqStringOrdinalIgnoreCase, string, Option<Action<T>>>()
                    .AddOrUpdateRange(available.Choose(exporter => registration(exporter).Map(apply => (exporter.Name, Some(apply)))))
                    .AddOrUpdate("none", None), unset);
            return (selected.Exists(static exporter => exporter.IsNone) ? [] : selected.Somes().Strict(), rejected);
        }
    }

    private static (Seq<T> Chosen, Seq<SettingRejection> Rejected) Select<T>(
        IConfiguration configuration, string variable, Func<HashMap<EqStringOrdinalIgnoreCase, string, T>> available, Option<string> unset = default) {
        string[] names = (Stated(configuration, variable) | unset)
            .Map(static text => text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)).IfNone([]);
        if (names.Length is 0)
            return ([], []);

        HashMap<EqStringOrdinalIgnoreCase, string, T> choices = available();
        (Seq<(string Name, Option<T> Value)> known, Seq<(string Name, Option<T> Value)> unknown) =
            toSeq(names.Distinct(StringComparer.OrdinalIgnoreCase)).Map(name => (Name: name, Value: choices.Find(name))).Partition(static item => item.Value.IsSome);
        string accepted = unknown.IsEmpty ? "" : string.Join(", ", Enumerable.Order(choices.Keys, StringComparer.OrdinalIgnoreCase));
        return (known.Choose(static item => item.Value).Strict(), unknown.Map(item => new SettingRejection(variable, item.Name, accepted)).Strict());
    }

    private static Option<string> Stated(IConfiguration configuration, string variable)
        => Optional(configuration[variable]).Filter(static text => !string.IsNullOrWhiteSpace(text));

    extension(IOpenTelemetryBuilder builder) {
        public IOpenTelemetryBuilder UseExporters(IConfiguration configuration, params ReadOnlySpan<SignalExporter> exporters)
            => builder.Apply(Plan(configuration, exporters));

        public IOpenTelemetryBuilder Apply(ExportPlan plan) {
            IServiceCollection services = builder.Services;
            _ = plan.Rejections.Iter(rejection => services.AddSingleton(rejection));
            _ = plan.Propagator.Iter(propagator => services.AddSingleton(propagator)
                .ConfigureOpenTelemetryTracerProvider((_, tracing) => tracing.AddInstrumentation(() => PropagatorScope.Install(propagator))));
            if (plan.Disabled)
                return builder.WithTracing(static tracing => tracing.SetSampler(new AlwaysOffSampler()));

            _ = plan.Traces.Head.Iter(_ => services.AddLogging(static logging => logging.AddTraceBasedSampler()));

            if (plan is { Traces: [var trace], Metrics: [var metric], Logs: [var log] }
                && (Some(trace), Some(metric), Some(log)) == (OtlpExporter.Traces, OtlpExporter.Metrics, OtlpExporter.Logs))
                return builder.UseOtlpExporter();

            _ = plan.Propagator.Filter(_ => plan.Traces.IsEmpty).Iter(_ => builder.WithTracing());
            _ = plan.Traces.Iter(configure => builder.WithTracing(configure));
            _ = plan.Metrics.Iter(configure => builder.WithMetrics(configure));
            _ = plan.Logs.Iter(configure => builder.WithLogging(configure));
            return builder;
        }
    }
}
