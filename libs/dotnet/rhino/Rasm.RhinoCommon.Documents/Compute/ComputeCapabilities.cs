using System.Globalization;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum ComputeProbe {
    None = 0,
    Version = 1 << 0,
    PlugIns = 1 << 1,
    Scripting = 1 << 2,
    All = Version | PlugIns | Scripting,
}

[SmartEnum<string>]
public sealed partial class ScriptLanguage {
    public static readonly ScriptLanguage Python3 = new("python3");
    public static readonly ScriptLanguage Python2 = new("python2");
    public static readonly ScriptLanguage CSharp = new("csharp");
}

public sealed record ScriptRuntime(bool Enabled, HashMap<ScriptLanguage, bool> Started, Option<string> Reason = default) {
    public bool Supports(ScriptLanguage language) => Started.ContainsKey(language);
}

public sealed record ComputeVersion(Version Rhino, Version Compute, Option<string> Commit);

public sealed record ComputeRequirements {
    public bool KeyAccepted { get; init; }

    public Option<Version> RhinoMinimum { get; init; }

    public Option<Version> RhinoMaximum { get; init; }

    public Option<Version> ComputeMinimum { get; init; }

    public Seq<ScriptLanguage> Languages { get; init; }

    public Seq<string> RhinoPlugIns { get; init; }

    public Seq<string> GrasshopperPlugIns { get; init; }

    internal ComputeProbe Probe
        => ((RhinoMinimum || RhinoMaximum || ComputeMinimum).IsSome ? ComputeProbe.Version : ComputeProbe.None)
            | (Languages.IsEmpty ? ComputeProbe.None : ComputeProbe.Scripting)
            | (RhinoPlugIns.IsEmpty && GrasshopperPlugIns.IsEmpty ? ComputeProbe.None : ComputeProbe.PlugIns);
}

public sealed record ComputeCapabilities(bool Healthy, bool KeyAccepted, bool AcceptsGzip) {
    public Option<int> ActiveChildren { get; init; }

    public Option<NodaTime.Duration> IdleSpan { get; init; }

    public Option<ComputeVersion> Version { get; init; }

    public Option<Instant> ServerTime { get; init; }

    public Option<ScriptRuntime> Scripting { get; init; }

    public Option<Map<string, string>> RhinoPlugIns { get; init; }

    public Option<Map<string, string>> GrasshopperPlugIns { get; init; }

    public Fin<ComputeCapabilities> Meets(ComputeRequirements wanted) {
        return Calls.Each(
            Seq(Fault.Unless(Healthy, RhinoReason.Unavailable, nameof(Healthy)), Fault.Unless(KeyAccepted || !wanted.KeyAccepted, RhinoReason.Declined, nameof(KeyAccepted)))
                + Released(nameof(wanted.RhinoMinimum), wanted.RhinoMinimum, static (held, bound) => held.Rhino >= bound)
                + Released(nameof(wanted.RhinoMaximum), wanted.RhinoMaximum, static (held, bound) => held.Rhino <= bound)
                + Released(nameof(wanted.ComputeMinimum), wanted.ComputeMinimum, static (held, bound) => held.Compute >= bound)
                + wanted.Languages.Map(language => Probed(nameof(Scripting), Scripting)
                    .Bind(runtime => Fault.Unless(runtime.Supports(language), RhinoReason.Unsupported, (language, runtime.Reason))))
                + Installed(nameof(RhinoPlugIns), wanted.RhinoPlugIns, RhinoPlugIns)
                + Installed(nameof(GrasshopperPlugIns), wanted.GrasshopperPlugIns, GrasshopperPlugIns),
            static (check, _) => check).Map(_ => this);

        Seq<Fin<Unit>> Released(string name, Option<Version> bound, Func<ComputeVersion, Version, bool> within)
            => bound.Map(limit => Probed(nameof(Version), Version).Bind(held => Fault.Unless(within(held, limit), RhinoReason.Mismatched, (name, limit, held)))).ToSeq();

        static Seq<Fin<Unit>> Installed(string name, Seq<string> plugIns, Option<Map<string, string>> installed)
            => plugIns.Map(plugIn => Probed(name, installed).Bind(held => Fault.Unless(
                toSeq(held.Keys).Exists(key => string.Equals(key, plugIn, StringComparison.OrdinalIgnoreCase)), RhinoReason.Missing, (name, plugIn))));

        static Fin<T> Probed<T>(string name, Option<T> value) => value.ToFin(Fault.Of(RhinoReason.Unfinished, name));
    }
}

public sealed record ComputeTimings(Map<string, NodaTime.Duration> Metrics) {
    public Option<NodaTime.Duration> Decode => Metric(nameof(Decode));

    public Option<NodaTime.Duration> Solve => Metric(nameof(Solve));

    public Option<NodaTime.Duration> Encode => Metric(nameof(Encode));

    public Option<NodaTime.Duration> Metric(string name)
        => toSeq(Metrics.Pairs).Filter(pair => string.Equals(pair.Key, name, StringComparison.OrdinalIgnoreCase)).Head.Map(static pair => pair.Value);

    public static Option<ComputeTimings> Parse(Option<string> header)
        => header
            .Map(static text => toSeq(text.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                .Choose(static entry => entry.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries) switch {
                    [var name, .. var parameters] => toSeq(parameters).Choose(Milliseconds).Head.Map(span => (Name: name, Span: span)),
                    _ => None,
                })
                .Fold(Map<string, NodaTime.Duration>(), static (metrics, row) => metrics.AddOrUpdate(row.Name, row.Span)))
            .Filter(static metrics => !metrics.IsEmpty)
            .Map(static metrics => new ComputeTimings(metrics));

    private static Option<NodaTime.Duration> Milliseconds(string parameter)
        => parameter.Split('=', 2, StringSplitOptions.TrimEntries) switch {
            [var key, var value] when key.Equals("dur", StringComparison.OrdinalIgnoreCase)
                && double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out double span) && double.IsFinite(span) && span >= 0d
                => NodaTime.Duration.FromMilliseconds(span),
            _ => None,
        };
}
