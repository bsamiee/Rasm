using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Logs;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SignalExporter(Option<Action<TracerProviderBuilder>> Traces, Option<Action<MeterProviderBuilder>> Metrics, Option<Action<LoggerProviderBuilder>> Logs) {
    public static SignalExporter Otlp { get; } = new(
        Some<Action<TracerProviderBuilder>>(static tracing => tracing.AddOtlpExporter()),
        Some<Action<MeterProviderBuilder>>(static metrics => metrics.AddOtlpExporter()),
        Some<Action<LoggerProviderBuilder>>(static logging => logging.AddOtlpExporter()));

    public static HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter> Known { get; } = HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter>(("otlp", Otlp));
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class TelemetrySignal {
    public static readonly TelemetrySignal Traces = new(
        "OTEL_TRACES_EXPORTER",
        static exporter => exporter.Traces.Map(static traces => fun((IOpenTelemetryBuilder sdk) => sdk.WithTracing(traces))),
        static sdk => sdk.WithTracing(static tracing => tracing.SetSampler(new AlwaysOffSampler())));

    public static readonly TelemetrySignal Metrics = new(
        "OTEL_METRICS_EXPORTER",
        static exporter => exporter.Metrics.Map(static metrics => fun((IOpenTelemetryBuilder sdk) => sdk.WithMetrics(metrics))),
        identity);

    public static readonly TelemetrySignal Logs = new(
        "OTEL_LOGS_EXPORTER",
        static exporter => exporter.Logs.Map(static logs => fun((IOpenTelemetryBuilder sdk) => sdk.WithLogging(logs))),
        identity);

    internal string Variable { get; }

    [UseDelegateFromConstructor]
    internal partial Option<Func<IOpenTelemetryBuilder, IOpenTelemetryBuilder>> Configure(SignalExporter exporter);

    [UseDelegateFromConstructor]
    internal partial IOpenTelemetryBuilder Fallback(IOpenTelemetryBuilder builder);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ConfiguredExporterExtensions {

    // --- [CONSTANTS]

    public const string LibraryScope = "Rasm.*";

    private const string NoValue = "none";

    private static readonly FrozenDictionary<string, Option<TextMapPropagator>> s_propagatorKinds = new Dictionary<string, Option<TextMapPropagator>>(StringComparer.OrdinalIgnoreCase) {
        ["tracecontext"] = Some<TextMapPropagator>(new TraceContextPropagator()),
        ["baggage"] = Some<TextMapPropagator>(new BaggagePropagator()),
        [NoValue] = None,
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    private static readonly string s_acceptedPropagators = string.Join(", ", s_propagatorKinds.Keys);

    // --- [EXPORTERS]

    extension(IOpenTelemetryBuilder builder) {
        public IOpenTelemetryBuilder UseConfiguredExporters(IConfiguration configuration, HashMap<EqStringOrdinalIgnoreCase, string, SignalExporter> exporters, Action<ResourceBuilder> resource) {
            ConfigurePropagators(builder.Services, configuration);
            bool disabled = Disabled(builder.Services, configuration);
            Seq<(TelemetrySignal Signal, SettingRejection Asked, Option<Func<IOpenTelemetryBuilder, IOpenTelemetryBuilder>> Configure)> named = (
                from signal in toSeq(TelemetrySignal.Items)
                where !disabled
                from names in Optional(configuration[signal.Variable]).ToSeq()
                from name in Tokens(names)
                where !string.Equals(name, NoValue, StringComparison.OrdinalIgnoreCase)
                let accepted = string.Join(", ", exporters.Filter(exporter => signal.Configure(exporter).IsSome).Keys.Add(NoValue))
                select (signal, new SettingRejection(signal.Variable, name, accepted), exporters.Find(name).Bind(signal.Configure))).Strict();
            named.Filter(static row => row.Configure.IsNone).Iter(row => builder.Services.AddSingleton(row.Asked));
            Seq<Func<IOpenTelemetryBuilder, IOpenTelemetryBuilder>> exported = named.Choose(static row => row.Configure);
            Seq<Func<IOpenTelemetryBuilder, IOpenTelemetryBuilder>> unexported =
                toSeq(TelemetrySignal.Items).Filter(signal => !named.Exists(row => row.Signal == signal && row.Configure.IsSome)).Map(static signal => fun<IOpenTelemetryBuilder, IOpenTelemetryBuilder>(signal.Fallback));
            return (exported + unexported).Fold(exported.IsEmpty ? builder : builder.ConfigureResource(resource), static (sdk, configure) => configure(sdk));
        }
    }

    private static bool Disabled(IServiceCollection services, IConfiguration configuration) {
        const string Variable = "OTEL_SDK_DISABLED";
        Option<string> input = Optional(configuration[Variable]).Filter(static text => !string.IsNullOrWhiteSpace(text));
        Option<bool> disabled = input.Bind(parseBool);
        input.Filter(_ => disabled.IsNone).Iter(text => services.AddSingleton(new SettingRejection(Variable, text, "true, false")));
        return disabled.Exists(identity);
    }

    private static void ConfigurePropagators(IServiceCollection services, IConfiguration configuration) {
        Seq<(string Name, Option<Option<TextMapPropagator>> Found)> parsed =
            Optional(configuration["OTEL_PROPAGATORS"]).ToSeq().Bind(Tokens).Map(static name => (name, s_propagatorKinds.TryGetValue(name, out Option<TextMapPropagator> found) ? Some(found) : None)).Strict();
        parsed.Filter(static row => row.Found.IsNone).Iter(row => services.AddSingleton(new SettingRejection("OTEL_PROPAGATORS", row.Name, s_acceptedPropagators)));
        Option<TextMapPropagator> propagator = parsed.Choose(static row => row.Found).Strict() switch {
            [] => None,
            var valid => valid.Choose(identity).Strict() switch {
                [var single] => Some(single),
                var active => Some<TextMapPropagator>(new CompositeTextMapPropagator(active)),
            },
        };
        propagator.Iter(Sdk.SetDefaultTextMapPropagator);
    }

    private static Seq<string> Tokens(string value)
        => toSeq(value.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct(StringComparer.OrdinalIgnoreCase));
}

public static class ProcessEnvironment {
    private static readonly SearchValues<char> s_keyChars = SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_");

    static ProcessEnvironment() => RuntimeHelpers.RunClassConstructor(typeof(Sdk).TypeHandle);

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program) {
        Propagators.DefaultTextMapPropagator.Inject(new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current), environment, (carrier, field, value) => carrier[Key(program, field)] = value);
        return unit;
    }

    public static ActivityContext Extract(Option<string> program) {
        PropagationContext parent = Propagators.DefaultTextMapPropagator.Extract(default, program, static (held, field) => Optional(Environment.GetEnvironmentVariable(Key(held, field))).ToSeq());
        Baggage.Current = parent.Baggage;
        return parent.ActivityContext;
    }

    public static string Key(Option<string> program, string name)
        => program.Match(Some: held => $"{held}_{name}", None: () => name) switch {
            "" => "_",
            [>= '0' and <= '9', ..] and var raw => Normalized($"_{raw}"),
            var raw => Normalized(raw),
        };

    private static string Normalized(string raw)
        => string.Create(raw.Length, raw, static (key, held) => {
            held.CopyTo(key);
            key.ReplaceAnyExcept(s_keyChars, '_');
            ignore(Ascii.ToUpperInPlace(key, out _));
        });
}
