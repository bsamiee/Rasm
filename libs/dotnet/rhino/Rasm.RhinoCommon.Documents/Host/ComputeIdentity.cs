using System.Collections.Generic;
using System.Globalization;
using System.Text.Json.Nodes;
using NodaTime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GrasshopperDataFormat {
    Resthopper = 0,
    Grasshopper = 1,
}

[Flags]
public enum ComputeProbe {
    Proxy = 0,
    Version = 1 << 0,
    PlugIns = 1 << 1,
    Scripting = 1 << 2,
    Mcp = 1 << 3,
    All = Version | PlugIns | Scripting | Mcp,
}

[SmartEnum<string>]
public sealed partial class ScriptLanguage {
    public static readonly ScriptLanguage Python3 = new("python3");
    public static readonly ScriptLanguage Python2 = new("python2");
    public static readonly ScriptLanguage CSharp = new("csharp");
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union MetadataValue(string, long, double, bool) {
    internal Fin<Unit> Validated(int maxTextLength)
        => this switch {
            string text => Fault.Unless(text.Length <= maxTextLength, RhinoReason.OutOfRange, text.Length),
            long => unit,
            double number => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number),
            bool => unit,
            null => Fault.Of(RhinoReason.Invalid, typeof(MetadataValue)),
        };

    internal JsonNode? Node
        => this switch {
            string text => JsonValue.Create(text),
            long number => JsonValue.Create(number),
            double number => JsonValue.Create(number),
            bool flag => JsonValue.Create(flag),
            null => null,
        };
}

public sealed record RequestMetadata {
    public const int MaxKeys = 16;
    public const int MaxKeyLength = 40;
    public const int MaxValueLength = 500;
    public const int MaxHeaderLength = 4096;

    private RequestMetadata(Map<string, MetadataValue> fields, string header) => (Fields, Header) = (fields, header);

    public Map<string, MetadataValue> Fields { get; }

    public string Header { get; }

    public static Fin<RequestMetadata> From(Seq<(string Key, MetadataValue Value)> entries)
        => from count in Fault.Unless(entries.Count is >= 1 and <= MaxKeys, RhinoReason.OutOfRange, entries.Count)
           from unique in Conversions.Unique(entries.Strict(), static row => row.Key, StringComparer.Ordinal)
           from valid in Calls.Each(unique, static (row, index) => (
                   Fault.Unless(row.Key.Length is >= 1 and <= MaxKeyLength, RhinoReason.OutOfRange, row.Key, index),
                   row.Value.Validated(MaxValueLength))
               .Apply(static (_, _) => unit)
               .As())
           let fields = toMap(unique)
           let header = new JsonObject(fields.Pairs.Select(static pair => KeyValuePair.Create(pair.Key, pair.Value.Node))).ToJsonString()
           from length in Fault.Unless(header.Length <= MaxHeaderLength, RhinoReason.OutOfRange, header.Length)
           select new RequestMetadata(fields, header);

    public Fin<RequestMetadata> With(string key, MetadataValue value) => From(toSeq(Fields.AddOrUpdate(key, value).Pairs));
}

public sealed record RequestIdentity {
    private RequestIdentity(Guid correlationId) => CorrelationId = correlationId;

    public Guid CorrelationId { get; }

    public Option<RequestMetadata> Metadata { get; private init; }

    public Option<TraceLink> Trace { get; private init; }

    public Option<NodaTime.Duration> Timeout { get; private init; }

    public Fin<RequestMetadata> Header
        => RequestMetadata.From(toSeq(Metadata.Map(static held => held.Fields).IfNone(Map<string, MetadataValue>.Empty)
            .AddOrUpdate(nameof(CorrelationId), CorrelationId.ToString()).Pairs));

    public static RequestIdentity Create(TimeProvider clock) => new(Guid.CreateVersion7(clock.GetUtcNow()));

    public static Fin<RequestIdentity> From(
        Guid correlationId, Option<RequestMetadata> metadata = default, Option<TraceLink> trace = default, Option<NodaTime.Duration> timeout = default)
        => (Fault.Unless(correlationId != Guid.Empty, RhinoReason.Invalid, correlationId),
                timeout.Traverse(static span => Fault.Unless(span > NodaTime.Duration.Zero, RhinoReason.OutOfRange, span)).As())
            .Apply((_, _) => new RequestIdentity(correlationId) { Metadata = metadata, Trace = trace, Timeout = timeout })
            .As();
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
                .Fold(Map<string, NodaTime.Duration>.Empty, static (metrics, row) => metrics.AddOrUpdate(row.Name, row.Span)))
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

public sealed record ComputeVersion(Version Rhino, Version Compute, Option<string> Commit);

public closed record ScriptRuntime {
    public sealed record Disabled(Option<string> Reason) : ScriptRuntime;

    public sealed record Unavailable(Option<string> Error) : ScriptRuntime;

    public sealed record Ready(HashMap<ScriptLanguage, bool> Started) : ScriptRuntime;

    public bool Supports(ScriptLanguage language) => this is Ready { Started: var started } && started.ContainsKey(language);
}

public sealed record ProxyStatus(bool Healthy, bool KeyAccepted, Option<int> ActiveChildren, Option<NodaTime.Duration> IdleSpan, bool AcceptsGzip);

public sealed record ComputeCapabilities(
    ProxyStatus Proxy,
    Option<ComputeVersion> Version,
    Option<Instant> ServerTime,
    Option<ScriptRuntime> Scripting,
    Option<Map<string, string>> RhinoPlugIns,
    Option<Map<string, string>> GrasshopperPlugIns,
    Option<bool> Mcp) {
    public Fin<ComputeCapabilities> Supports(Seq<ComputeRequirement> requirements)
        => Calls.Each(requirements, (requirement, _) => requirement.Check(this)).Map(_ => this);
}

public closed record ComputeRequirement {
    public sealed record Healthy : ComputeRequirement;

    public sealed record KeyAccepted : ComputeRequirement;

    public sealed record RhinoRelease(Version Lower, Option<Version> Upper) : ComputeRequirement;

    public sealed record ComputeRelease(Version Lower) : ComputeRequirement;

    public sealed record Language(ScriptLanguage Script) : ComputeRequirement;

    public sealed record RhinoPlugIn(string Name) : ComputeRequirement;

    public sealed record GrasshopperPlugIn(string Name) : ComputeRequirement;

    public sealed record Mcp : ComputeRequirement;

    internal ComputeProbe Probe
        => this switch {
            Healthy or KeyAccepted => ComputeProbe.Proxy,
            RhinoRelease or ComputeRelease => ComputeProbe.Version,
            Language => ComputeProbe.Scripting,
            RhinoPlugIn or GrasshopperPlugIn => ComputeProbe.PlugIns,
            Mcp => ComputeProbe.Mcp,
        };

    public Fin<Unit> Check(ComputeCapabilities held)
        => this switch {
            Healthy => Fault.Unless(held.Proxy.Healthy, RhinoReason.Unavailable, this),
            KeyAccepted => Fault.Unless(held.Proxy.KeyAccepted, RhinoReason.Declined, this),
            RhinoRelease { Lower: var lower, Upper: var upper } => Probed(held.Version)
                .Bind(version => Fault.Unless(version.Rhino >= lower && upper.ForAll(bound => version.Rhino <= bound), RhinoReason.Mismatched, (this, version.Rhino))),
            ComputeRelease { Lower: var lower } => Probed(held.Version).Bind(version => Fault.Unless(version.Compute >= lower, RhinoReason.Mismatched, (this, version.Compute))),
            Language { Script: var script } => Probed(held.Scripting).Bind(runtime => Fault.Unless(runtime.Supports(script), RhinoReason.Unsupported, (this, runtime))),
            RhinoPlugIn { Name: var name } => Probed(held.RhinoPlugIns).Bind(installed => Fault.Unless(Installed(installed, name), RhinoReason.Missing, this)),
            GrasshopperPlugIn { Name: var name } => Probed(held.GrasshopperPlugIns).Bind(installed => Fault.Unless(Installed(installed, name), RhinoReason.Missing, this)),
            Mcp => Probed(held.Mcp).Bind(enabled => Fault.Unless(enabled, RhinoReason.Unsupported, this)),
        };

    internal static ComputeProbe Probes(Seq<ComputeRequirement> requirements) => requirements.Fold(ComputeProbe.Proxy, static (probe, requirement) => probe | requirement.Probe);

    private Fin<T> Probed<T>(Option<T> value) => value.ToFin(Fault.Of(RhinoReason.Unfinished, this));

    private static bool Installed(Map<string, string> installed, string name) => toSeq(installed.Keys).Exists(held => string.Equals(held, name, StringComparison.OrdinalIgnoreCase));
}
