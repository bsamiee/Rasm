using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ProcessEnvironment {
    private static readonly FrozenSet<string> s_fields = Exporters.Propagation.Values.Somes()
        .SelectMany(static propagator => propagator.Fields ?? Enumerable.Empty<string>()).ToFrozenSet(StringComparer.Ordinal);

    static ProcessEnvironment() => RuntimeHelpers.RunClassConstructor(typeof(Sdk).TypeHandle);

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program) {
        TextMapPropagator propagator = Propagators.DefaultTextMapPropagator;
        System.Collections.Generic.HashSet<string> stale = s_fields.Concat(propagator.Fields ?? Enumerable.Empty<string>())
            .Select(field => Key(program, field)).ToHashSet(StringComparer.Ordinal);
        propagator.Inject(new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current), environment, (carrier, field, value) => {
            string key = Key(program, field);
            carrier[key] = value;
            stale.Remove(key);
        });
        return toSeq(stale).Iter(key => environment.Remove(key));
    }

    public static ActivityContext Extract(Option<string> program) {
        PropagationContext parent = Read(program);
        Baggage.Current = parent.Baggage;
        return parent.ActivityContext;
    }

    public static T WithInherited<T>(Option<string> program, Func<ActivityContext, T> operation) {
        PropagationContext parent = Read(program);
        Baggage previous = Baggage.Current;
        try {
            if (parent.Baggage.Count is > 0 || parent.ActivityContext.TraceId != default)
                Baggage.Current = parent.Baggage;
            return operation(parent.ActivityContext);
        } finally {
            Baggage.Current = previous;
        }
    }

    private static PropagationContext Read(Option<string> program)
        => Propagators.DefaultTextMapPropagator.Extract(
            default, program, static (held, field) => Optional(Environment.GetEnvironmentVariable(Key(held, field))).ToSeq());

    public static string Key(Option<string> program, string name)
        => program.Match(Some: held => $"{held}_{name}", None: () => name) switch {
            "" => "_",
            var raw => string.Concat((char.IsAsciiDigit(raw[0]) ? $"_{raw}" : raw)
                .Select(static letter => char.IsAsciiLetterOrDigit(letter) ? char.ToUpperInvariant(letter) : '_')),
        };
}
