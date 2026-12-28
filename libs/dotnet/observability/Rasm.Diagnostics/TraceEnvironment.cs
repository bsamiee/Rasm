using System.Collections.Generic;
using System.Diagnostics;
using System.Text.RegularExpressions;

namespace Rasm.Diagnostics;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class TraceEnvironment {
    [GeneratedRegex(@"\A(?=[0-9]|\z)|[^A-Za-z0-9_]")]
    private static partial Regex InvalidCharacters { get; }

    public static string Key(Option<string> program, string name)
        => InvalidCharacters.Replace(program.Map(prefix => $"{prefix}_{name}").IfNone(name), "_").ToUpperInvariant();

    public static Unit Inject(IDictionary<string, string?> environment, Option<string> program = default) {
        DistributedContextPropagator propagator = DistributedContextPropagator.Current;
        foreach (string field in propagator.Fields)
            _ = environment.Remove(Key(program, field));
        propagator.Inject(Activity.Current, (Program: program, Variables: environment), static (carrier, field, value) => {
            if (carrier is (Option<string> name, IDictionary<string, string?> variables))
                variables[Key(name, field)] = value;
        });
        return unit;
    }

    public static Option<ActivityContext> Parent(Option<string> program = default) {
        DistributedContextPropagator.Current.ExtractTraceIdAndState(program, static (object? carrier, string field, out string? value, out IEnumerable<string>? values) => {
            value = carrier is Option<string> name ? Environment.GetEnvironmentVariable(Key(name, field)) : null;
            values = null;
        }, out string? parent, out string? state);
        return ActivityContext.TryParse(parent, state, isRemote: true, out ActivityContext context) ? Some(context) : None;
    }
}
