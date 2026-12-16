using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using OpenTelemetry;
using OpenTelemetry.Context.Propagation;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ProcessEnvironment {
    private static readonly FrozenSet<string> s_fields = Exporters.Propagation.Values.Somes().SelectMany(static propagator => propagator.Fields ?? Enumerable.Empty<string>()).ToFrozenSet(StringComparer.Ordinal);

    static ProcessEnvironment() => RuntimeHelpers.RunClassConstructor(typeof(Sdk).TypeHandle);

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program) {
        TextMapPropagator propagator = Propagators.DefaultTextMapPropagator;
        toSeq(s_fields.Union(propagator.Fields ?? Enumerable.Empty<string>(), StringComparer.Ordinal)).Iter(field => environment.Remove(Key(program, field)));
        propagator.Inject(new PropagationContext(Activity.Current?.Context ?? default, Baggage.Current), environment, (carrier, field, value) => carrier[Key(program, field)] = value);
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
            var raw => string.Concat((char.IsAsciiDigit(raw[0]) ? $"_{raw}" : raw).Select(static letter => char.IsAsciiLetterOrDigit(letter) ? char.ToUpperInvariant(letter) : '_')),
        };
}
