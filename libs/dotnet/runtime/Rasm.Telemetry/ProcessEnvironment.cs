using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;

namespace Rasm.Telemetry;

// --- [LIFETIME] ------------------------------------------------------------------------

public sealed class PropagatorScope : IDisposable {
    private static readonly Lock s_gate = new();
    private static ImmutableList<PropagatorScope> s_scopes = [];
    private static Option<TextMapPropagator> s_previous;

    private PropagatorScope(TextMapPropagator propagator) => Propagator = propagator;

    public TextMapPropagator Propagator { get; }

    internal static PropagatorScope Install(TextMapPropagator propagator) {
        ArgumentNullException.ThrowIfNull(propagator);
        lock (s_gate) {
            TextMapPropagator current = Propagators.DefaultTextMapPropagator;
            PropagatorScope scope = new(propagator);
            (s_scopes, s_previous) = s_scopes is [.., var top] && ReferenceEquals(current, top.Propagator)
                ? (s_scopes.Add(scope), s_previous)
                : ([scope], Some(current));
            Sdk.SetDefaultTextMapPropagator(propagator);
            return scope;
        }
    }

    public void Dispose() {
        lock (s_gate) {
            bool restore = s_scopes is [.., var top] && ReferenceEquals(top, this) && ReferenceEquals(Propagators.DefaultTextMapPropagator, Propagator);
            s_scopes = s_scopes.Remove(this);
            _ = (restore, s_scopes) switch {
                (true, [.., var next]) => fun(() => Sdk.SetDefaultTextMapPropagator(next.Propagator))(),
                (true, _) => s_previous.Iter(Sdk.SetDefaultTextMapPropagator),
                _ => unit,
            };
            s_previous = s_scopes.IsEmpty ? None : s_previous;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class ProcessEnvironment {
    private static readonly Seq<string> s_fields = toSeq(Enumerable.SelectMany(Exporters.Propagation.Values.Somes(), static propagator => propagator.Fields ?? Enumerable.Empty<string>()))
        .Distinct(StringComparer.Ordinal).Strict();

    private static readonly SearchValues<char> s_normalized = SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_");

    static ProcessEnvironment() => RuntimeHelpers.RunClassConstructor(typeof(Sdk).TypeHandle);

    public static PropagatorScope UsePropagator(TextMapPropagator propagator) => PropagatorScope.Install(propagator);

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program)
        => Inject(environment, program, new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current));

    public static Unit Inject(
        IDictionary<string, string?> environment, Option<string> program, PropagationContext context, Option<TextMapPropagator> propagator = default) {
        TextMapPropagator active = propagator.IfNone(static () => Propagators.DefaultTextMapPropagator);
        Dictionary<string, string> outgoing = [with(StringComparer.Ordinal)];
        active.Inject(context, (Program: program, Fields: outgoing), static (carrier, field, value) => carrier.Fields[Key(carrier.Program, field)] = value);
        _ = (s_fields + toSeq(active.Fields ?? Enumerable.Empty<string>()))
            .Map(field => Key(program, field))
            .Filter(key => !outgoing.ContainsKey(key))
            .Distinct(StringComparer.Ordinal)
            .Iter(key => environment.Remove(key));
        return toSeq(outgoing).Iter(field => environment[field.Key] = field.Value);
    }

    public static Option<PropagationContext> Read(
        Option<string> program, Option<IReadOnlyDictionary<string, string?>> environment = default, Option<TextMapPropagator> propagator = default)
        => ExtractContext(program, environment, propagator) switch {
            var context when context.ActivityContext.TraceId != default || context.Baggage.Count is > 0 => Some(context),
            _ => None,
        };

    public static ActivityContext Extract(Option<string> program) {
        PropagationContext parent = ExtractContext(program, None, None);
        Baggage.Current = parent.Baggage;
        return parent.ActivityContext;
    }

    public static T Within<T>(
        Option<string> program,
        Func<Option<ActivityContext>, T> operation,
        Option<IReadOnlyDictionary<string, string?>> environment = default,
        Option<TextMapPropagator> propagator = default)
        => Read(program, environment, propagator).Match(
            Some: parent => {
                Baggage previous = Baggage.Current;
                try {
                    Baggage.Current = parent.Baggage;
                    return operation(parent.ActivityContext.TraceId != default ? Some(parent.ActivityContext) : None);
                } finally {
                    Baggage.Current = previous;
                }
            },
            None: () => operation(None));

    public static IO<T> Inherited<T>(
        Option<string> program,
        Func<Option<ActivityContext>, IO<T>> operation,
        Option<IReadOnlyDictionary<string, string?>> environment = default,
        Option<TextMapPropagator> propagator = default)
        => IO.liftVAsync(env => Read(program, environment, propagator).Match<ValueTask<T>>(
            Some: async parent => {
                Baggage previous = Baggage.Current;
                try {
                    Baggage.Current = parent.Baggage;
                    return await operation(parent.ActivityContext.TraceId != default ? Some(parent.ActivityContext) : None)
                        .RunAsync(env).ConfigureAwait(false);
                } finally {
                    Baggage.Current = previous;
                }
            },
            None: () => operation(None).RunAsync(env)));

    public static T WithInherited<T>(Option<string> program, Func<ActivityContext, T> operation)
        => Within(program, parent => operation(parent.IfNone(default(ActivityContext))));

    public static string Key(Option<string> program, string name)
        => program.Match(Some: held => held + "_" + name, None: () => name) switch {
            "" => "_",
            var raw when !char.IsAsciiDigit(raw[0]) && !raw.AsSpan().ContainsAnyExcept(s_normalized) => raw,
            var raw => InvalidEnvironmentCharacters.Replace(char.IsAsciiDigit(raw[0]) ? "_" + raw : raw, "_").ToUpperInvariant(),
        };

    private static PropagationContext ExtractContext(
        Option<string> program, Option<IReadOnlyDictionary<string, string?>> environment, Option<TextMapPropagator> propagator) {
        TextMapPropagator active = propagator.IfNone(static () => Propagators.DefaultTextMapPropagator);
        return environment.Match(
            Some: variables => active.Extract(
                default, (Program: program, Variables: variables),
                static (carrier, field) => carrier.Variables.TryGetValue(Key(carrier.Program, field), out string? value) && value is not null ? [value] : []),
            None: () => active.Extract(
                default, program,
                static (held, field) => Environment.GetEnvironmentVariable(Key(held, field)) is { } value ? [value] : []));
    }

    [GeneratedRegex("[^A-Za-z0-9_]")]
    private static partial Regex InvalidEnvironmentCharacters { get; }
}
