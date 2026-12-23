using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Context;
using OpenTelemetry.Context.Propagation;
using OpenTelemetry.Trace;

namespace Rasm.Telemetry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PropagatorScope : IDisposable {
    private static readonly Lock s_gate = new();
    private static readonly LinkedList<TextMapPropagator> s_defaults = new();
    private readonly LinkedListNode<TextMapPropagator> _entry;

    static PropagatorScope() => RuntimeHelpers.RunClassConstructor(typeof(Sdk).TypeHandle);

    private PropagatorScope(LinkedListNode<TextMapPropagator> entry) => _entry = entry;

    public TextMapPropagator Propagator => _entry.Value;
    internal static TextMapPropagator Current => Propagators.DefaultTextMapPropagator;

    internal static PropagatorScope Install(TextMapPropagator propagator) {
        lock (s_gate) {
            TextMapPropagator previous = Current;
            Sdk.SetDefaultTextMapPropagator(propagator);
            if (!ReferenceEquals(s_defaults.Last?.Value, previous)) {
                s_defaults.Clear();
                s_defaults.AddLast(previous);
            }

            return new(s_defaults.AddLast(propagator));
        }
    }

    public void Dispose() {
        lock (s_gate) {
            if (_entry.List is null)
                return;
            if (!ReferenceEquals(s_defaults.Last?.Value, Current)) {
                s_defaults.Clear();
                return;
            }

            if (_entry.Next is null && _entry.Previous is { } restore)
                Sdk.SetDefaultTextMapPropagator(restore.Value);
            s_defaults.Remove(_entry);
            if (s_defaults.Count is 1)
                s_defaults.Clear();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class ProcessEnvironment {
    public static HashMap<EqStringOrdinalIgnoreCase, string, TextMapPropagator> PropagatorCatalog { get; } =
        HashMap<EqStringOrdinalIgnoreCase, string, TextMapPropagator>(
            ("tracecontext", new TraceContextPropagator()), ("baggage", new BaggagePropagator()), ("none", new CompositeTextMapPropagator([])));

    private static readonly FrozenSet<string> s_fields = PropagatorCatalog.Values
        .SelectMany(static propagator => propagator.Fields ?? Enumerable.Empty<string>()).ToFrozenSet(StringComparer.Ordinal);
    private static readonly AsyncLocal<(TextMapPropagator Propagator, (Activity? Entry, ActivityContext Context)? Parent)?> s_context = new();
    private const string BaggageSlot = "otel.baggage";

    [GeneratedRegex(@"\A(?=[0-9]|\z)|[^A-Za-z0-9_]")]
    private static partial Regex InvalidEnvironmentCharacters { get; }

    public static TextMapPropagator Propagator => s_context.Value?.Propagator ?? PropagatorScope.Current;

    public static PropagationContext Current {
        get {
            Activity? activity = Activity.Current;
            ActivityContext local = activity?.Context ?? default;
            return new(InheritedParent(activity, local).IfNone(local), Baggage.Current);
        }
    }

    public static PropagatorScope UsePropagator(TextMapPropagator propagator) => PropagatorScope.Install(propagator);

    public static IServiceCollection RegisterPropagator(IServiceCollection services, TextMapPropagator propagator)
        => services.AddSingleton(propagator)
            .ConfigureOpenTelemetryTracerProvider((_, builder) => builder.AddInstrumentation(() => UsePropagator(propagator)));

    public static IReadOnlyDictionary<string, string?> Encode(
        PropagationContext context, Option<string> program = default, Option<TextMapPropagator> propagator = default, bool includeUnset = false) {
        TextMapPropagator active = propagator.IfNone(static () => Propagator);
        Dictionary<string, string?> outgoing = [with(StringComparer.Ordinal)];
        active.Inject(context, (Program: program, Fields: outgoing),
            static (carrier, field, value) => carrier.Fields[Key(carrier.Program, field)] = value);

        foreach (string field in includeUnset ? s_fields.Concat(active.Fields ?? Enumerable.Empty<string>()) : [])
            _ = outgoing.TryAdd(Key(program, field), value: null);
        return outgoing.AsReadOnly();
    }

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program = default)
        => Inject(environment, program, Current);

    public static Unit Inject(
        IDictionary<string, string?> environment, Option<string> program, PropagationContext context, Option<TextMapPropagator> propagator = default) {
        foreach ((string key, string? value) in Encode(context, program, propagator, includeUnset: true))
            _ = value is null ? ignore(environment.Remove(key)) : ignore(environment[key] = value);
        return unit;
    }

    public static Option<PropagationContext> Read(
        Option<string> program = default, Option<IReadOnlyDictionary<string, string?>> environment = default, Option<TextMapPropagator> propagator = default) {
        Func<string, string?> lookup = environment.Match<Func<string, string?>>(
            Some: static variables => variables.GetValueOrDefault, None: static () => Environment.GetEnvironmentVariable);
        PropagationContext context = propagator.IfNone(static () => Propagator).Extract(default, (Program: program, Lookup: lookup),
            static (carrier, field) => carrier.Lookup(Key(carrier.Program, field)) is { } value ? [value] : []);
        return HasTraceIdentity(context.ActivityContext) || context.Baggage.Count > 0 ? Some(context) : None;
    }

    public static ActivityContext Extract(Option<string> program) {
        PropagationContext context = Read(program).IfNone(default(PropagationContext));
        _ = AttachBaggage(context.Baggage);
        return context.ActivityContext;
    }

    public static T Within<T>(
        Option<string> program, Func<Option<ActivityContext>, T> operation,
        Option<IReadOnlyDictionary<string, string?>> environment = default, Option<TextMapPropagator> propagator = default) {
        Option<TextMapPropagator> active = Some(propagator.IfNone(static () => Propagator));
        return Within(Read(program, environment, active).IfNone(static () => new PropagationContext(default, Baggage.Current)), operation, active);
    }

    public static T Within<T>(
        PropagationContext context, Func<Option<ActivityContext>, T> operation, Option<TextMapPropagator> propagator = default) {
        (TextMapPropagator Propagator, (Activity? Entry, ActivityContext Context)? Parent)? previous = s_context.Value;
        Activity? entry = Activity.Current;
        ActivityContext incoming = context.ActivityContext;
        object? previousBaggage = AttachBaggage(context.Baggage);
        try {
            s_context.Value = (propagator.IfNone(static () => Propagator), HasTraceIdentity(incoming) ? (Entry: entry, Context: incoming) : previous?.Parent);
            return operation(InheritedParent(entry, entry?.Context ?? default));
        } finally {
            s_context.Value = previous;
            RuntimeContext.SetValue(BaggageSlot, previousBaggage);
        }
    }

    public static IO<T> Inherited<T>(
        Option<string> program, Func<Option<ActivityContext>, IO<T>> operation,
        Option<IReadOnlyDictionary<string, string?>> environment = default, Option<TextMapPropagator> propagator = default)
        => IO.liftVAsync(env => Within(program, parent => operation(parent).RunAsync(env), environment, propagator));

    public static IO<T> Inherited<T>(
        PropagationContext context, Func<Option<ActivityContext>, IO<T>> operation, Option<TextMapPropagator> propagator = default)
        => IO.liftVAsync(env => Within(context, parent => operation(parent).RunAsync(env), propagator));

    public static T WithInherited<T>(Option<string> program, Func<ActivityContext, T> operation)
        => Within(program, parent => operation(parent.IfNone(default(ActivityContext))));

    public static string Key(Option<string> program, string name)
        => InvalidEnvironmentCharacters.Replace(program.Map(prefix => $"{prefix}_{name}").IfNone(name), "_").ToUpperInvariant();

    private static bool HasTraceIdentity(ActivityContext context) => context.TraceId != default && context.SpanId != default;

    private static Option<ActivityContext> InheritedParent(Activity? activity, ActivityContext local)
        => s_context.Value?.Parent is { } parent && (ReferenceEquals(activity, parent.Entry) || !HasTraceIdentity(local)) ? Some(parent.Context) : None;

    private static object? AttachBaggage(Baggage baggage) {
        _ = Baggage.Current;
        object? previous = RuntimeContext.GetValue(BaggageSlot);
        RuntimeContext.SetValue(BaggageSlot, value: null);
        Baggage.Current = baggage;
        return previous;
    }
}
