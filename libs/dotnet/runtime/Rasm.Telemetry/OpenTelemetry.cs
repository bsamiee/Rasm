using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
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
            if (Disabled(builder.Services, configuration))
                return toSeq(TelemetrySignal.Items).Fold(builder, static (sdk, signal) => signal.Fallback(sdk));
            Seq<(TelemetrySignal Signal, SettingRejection Asked, Option<Func<IOpenTelemetryBuilder, IOpenTelemetryBuilder>> Configure)> named = (
                from signal in toSeq(TelemetrySignal.Items)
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

    private static bool Disabled(IServiceCollection services, IConfiguration configuration) =>
        Optional(configuration["OTEL_SDK_DISABLED"]).Filter(static text => !string.IsNullOrWhiteSpace(text)).Match(
            Some: text => {
                if (bool.TryParse(text, out bool disabled))
                    return disabled;
                services.AddSingleton(new SettingRejection("OTEL_SDK_DISABLED", text, "true, false"));
                return false;
            },
            None: static () => false);

    private static void ConfigurePropagators(IServiceCollection services, IConfiguration configuration) {
        Seq<string> names = Optional(configuration["OTEL_PROPAGATORS"]).ToSeq().Bind(Tokens).Strict();
        if (names.IsEmpty)
            return;
        Seq<(string Name, Option<Option<TextMapPropagator>> Found)> parsed =
            names.Map(static name => (name, s_propagatorKinds.TryGetValue(name, out Option<TextMapPropagator> found) ? Some(found) : None)).Strict();
        parsed.Filter(static row => row.Found.IsNone).Iter(row => services.AddSingleton(new SettingRejection("OTEL_PROPAGATORS", row.Name, s_acceptedPropagators)));
        Seq<Option<TextMapPropagator>> valid = parsed.Choose(static row => row.Found).Strict();
        if (valid.IsEmpty)
            return;
        Seq<TextMapPropagator> active = valid.Choose(identity).Strict();
        Sdk.SetDefaultTextMapPropagator(active switch {
            [var single] => single,
            var propagators => new CompositeTextMapPropagator(propagators),
        });
    }

    private static Seq<string> Tokens(string value) =>
        toSeq(value.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct(StringComparer.OrdinalIgnoreCase));
}

public static class ProcessEnvironment {
    private static readonly SearchValues<char> s_normalizedChars = SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_");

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

    public static string Key(Option<string> program, string name) {
        string raw = program.Match(Some: held => $"{held}_{name}", None: () => name);
        if (raw.Length is 0)
            return "_";
        if (!char.IsAsciiDigit(raw[0]) && !raw.AsSpan().ContainsAnyExcept(s_normalizedChars))
            return raw;
        int prefix = char.IsAsciiDigit(raw[0]) ? 1 : 0;
        return string.Create(raw.Length + prefix, (raw, prefix), static (buffer, state) => {
            if (state.prefix is 1)
                buffer[0] = '_';
            for (int index = 0; index < state.raw.Length; index++) {
                char letter = state.raw[index];
                buffer[index + state.prefix] = char.IsAsciiLetterOrDigit(letter) ? char.ToUpperInvariant(letter) : '_';
            }
        });
    }
}
