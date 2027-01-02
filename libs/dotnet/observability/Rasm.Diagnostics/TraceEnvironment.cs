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

    public static Func<string, string?> Reader(Option<string> program = default, Option<IReadOnlyDictionary<string, string?>> environment = default)
        => environment.Match<Func<string, string?>>(
            Some: variables => field => variables.GetValueOrDefault(Key(program, field)),
            None: () => field => Environment.GetEnvironmentVariable(Key(program, field)));

    public static Option<ActivityContext> Parent(Option<string> program = default, Option<IReadOnlyDictionary<string, string?>> environment = default) {
        DistributedContextPropagator.Current.ExtractTraceIdAndState(Reader(program, environment), static (carrier, field, out value, out values) => {
            value = (carrier as Func<string, string?>)?.Invoke(field);
            values = null;
        }, out string? parent, out string? state);
        return ActivityContext.TryParse(parent, state, isRemote: true, out ActivityContext context) ? Some(context) : None;
    }
}
