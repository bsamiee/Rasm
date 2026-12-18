using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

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

    // --- [SIGNALS]

    public static (string Name, Action<TracerProviderBuilder> Traces, Action<MeterProviderBuilder> Metrics, Action<LoggerProviderBuilder> Logs) Otlp { get; } = (
        "otlp", static tracing => tracing.AddOtlpExporter(), static metrics => metrics.AddOtlpExporter(), static logging => logging.AddOtlpExporter());

    public static SignalExporter OtlpExporter { get; } = new(Otlp.Name, Otlp.Traces, Otlp.Metrics, Otlp.Logs);

    public static ExportPlan Plan(IConfiguration configuration, params ReadOnlySpan<SignalExporter> exporters) {
        const string Disabled = "OTEL_SDK_DISABLED";
        (bool disabled, Option<SettingRejection> disableRejection) = configuration[Disabled] switch {
            null => (false, None),
            var text when string.IsNullOrWhiteSpace(text) => (false, None),
            var text when bool.TryParse(text, out bool flag) => (flag, None),
            var text => (false, Some(new SettingRejection(Disabled, text, "true, false"))),
        };
        ExportPlan plan = new(disabled, None, [], [], [], disableRejection.ToSeq());
        return disabled ? plan : Configured(plan, configuration, [.. exporters]);
    }

    private static ExportPlan Configured(ExportPlan plan, IConfiguration configuration, Seq<SignalExporter> exporters) {
        (Seq<Option<TextMapPropagator>> propagators, Seq<SettingRejection> rejected) = Select(configuration, "OTEL_PROPAGATORS", Propagation);
        Option<TextMapPropagator> propagator = propagators.IsEmpty
            ? None
            : propagators.Somes() switch {
                [var single] => Some(single),
                var many => Some<TextMapPropagator>(new CompositeTextMapPropagator(many)),
            };
        (Seq<Action<TracerProviderBuilder>> traces, Seq<SettingRejection> traceRejections) =
            Signals(configuration, "OTEL_TRACES_EXPORTER", exporters.Map(static item => (item.Name, item.Traces)));
        (Seq<Action<MeterProviderBuilder>> metrics, Seq<SettingRejection> metricRejections) =
            Signals(configuration, "OTEL_METRICS_EXPORTER", exporters.Map(static item => (item.Name, item.Metrics)));
        (Seq<Action<LoggerProviderBuilder>> logs, Seq<SettingRejection> logRejections) =
            Signals(configuration, "OTEL_LOGS_EXPORTER", exporters.Map(static item => (item.Name, item.Logs)));
        return plan with {
            Propagator = propagator,
            Traces = traces,
            Metrics = metrics,
            Logs = logs,
            Rejections = (plan.Rejections + rejected + traceRejections + metricRejections + logRejections).Strict(),
        };
    }

    extension(IOpenTelemetryBuilder builder) {
        public IOpenTelemetryBuilder UseConfiguredExporters(
            IConfiguration configuration,
            params ReadOnlySpan<(string Name, Action<TracerProviderBuilder>? Traces, Action<MeterProviderBuilder>? Metrics, Action<LoggerProviderBuilder>? Logs)> exporters)
            => builder.Apply(Plan(configuration, System.Array.ConvertAll(exporters.ToArray(), static exporter =>
                new SignalExporter(exporter.Name, Optional(exporter.Traces), Optional(exporter.Metrics), Optional(exporter.Logs)))));

        public IOpenTelemetryBuilder UseExporters(IConfiguration configuration, params ReadOnlySpan<SignalExporter> exporters)
            => builder.Apply(Plan(configuration, exporters));

        public IOpenTelemetryBuilder Apply(ExportPlan plan) {
            IServiceCollection services = builder.Services;
            _ = plan.Rejections.Iter(rejection => services.AddSingleton(rejection));
            _ = plan.Propagator.Filter(_ => !plan.Disabled).Iter(propagator => {
                _ = services.AddSingleton(propagator)
                    .AddSingleton(_ => ProcessEnvironment.UsePropagator(propagator))
                    .ConfigureOpenTelemetryTracerProvider(static (provider, _) => ignore(provider.GetRequiredService<PropagatorScope>()));
            });
            _ = plan.Disabled || plan.Traces.IsEmpty
                ? ignore(builder.WithTracing(static provider => provider.SetSampler(new AlwaysOffSampler())))
                : ignore(services.AddLogging(static logging => logging.AddTraceBasedSampler()));
            return plan switch {
                { Disabled: true } => builder,
                { Traces: [var trace], Metrics: [var metric], Logs: [var log] } when (trace, metric, log) == (Otlp.Traces, Otlp.Metrics, Otlp.Logs) => builder.UseOtlpExporter(),
                _ => ConfigureProviders(builder, plan),
            };
        }
    }

    private static IOpenTelemetryBuilder ConfigureProviders(IOpenTelemetryBuilder builder, ExportPlan plan) {
        _ = plan.Traces.Iter(build => builder.WithTracing(build));
        _ = plan.Metrics.Iter(build => builder.WithMetrics(build));
        _ = plan.Logs.Iter(build => builder.WithLogging(build));
        return builder;
    }

    // --- [PLANNING]

    private static (Seq<Action<T>> Chosen, Seq<SettingRejection> Rejected) Signals<T>(
        IConfiguration configuration, string variable, Seq<(string Name, Option<Action<T>> Configure)> candidates) {
        (Seq<Option<Action<T>>> chosen, Seq<SettingRejection> rejected) = Select(
            configuration,
            variable,
            HashMap<EqStringOrdinalIgnoreCase, string, Option<Action<T>>>()
                .AddOrUpdateRange(candidates.Choose(static item => item.Configure.Map(apply => (item.Name, Some(apply)))))
                .AddOrUpdate(NoExporter, None));
        return (chosen.Somes().Strict(), rejected);
    }

    private static (Seq<T> Chosen, Seq<SettingRejection> Rejected) Select<T>(
        IConfiguration configuration, string variable, HashMap<EqStringOrdinalIgnoreCase, string, T> choices) {
        string accepted = string.Join(", ", Enumerable.Order(choices.Keys, StringComparer.OrdinalIgnoreCase));
        Seq<(string Name, Option<T> Found)> parsed = Optional(configuration[variable]).ToSeq()
            .Bind(static text => toSeq(text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct(StringComparer.OrdinalIgnoreCase)))
            .Map(name => (name, choices.Find(name))).Strict();
        return (
            parsed.Choose(static item => item.Found).Strict(),
            parsed.Filter(static item => item.Found.IsNone)
                .Map(item => new SettingRejection(variable, item.Name, accepted)).Strict());
    }

    // --- [PROPAGATION]

    private const string NoExporter = "none";

    internal static HashMap<EqStringOrdinalIgnoreCase, string, Option<TextMapPropagator>> Propagation { get; } =
        HashMap<EqStringOrdinalIgnoreCase, string, Option<TextMapPropagator>>(
            ("tracecontext", Some<TextMapPropagator>(new TraceContextPropagator())),
            ("baggage", Some<TextMapPropagator>(new BaggagePropagator())),
            (NoExporter, None));
}
