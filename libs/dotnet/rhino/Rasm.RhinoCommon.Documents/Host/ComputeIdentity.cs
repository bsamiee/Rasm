using System.Globalization;
using System.Text;
using System.Text.Json;
using NodaTime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GrasshopperDataFormat {
    Resthopper = 0,
    Grasshopper = 1,
}

[Flags]
public enum ComputeFeatures {
    None = 0,
    ProxyHealth = 1 << 0,
    KeyValidated = 1 << 1,
    VersionInfo = 1 << 2,
    Geometry = 1 << 3,
    Grasshopper = 1 << 4,
    NativeGrasshopperArchive = 1 << 5,
    Scripting = 1 << 6,
    Mcp = 1 << 7,
    GzipCompression = 1 << 8,
}

[Flags]
public enum ComputeProbe {
    ProxyOnly = 0,
    Version = 1 << 0,
    PlugIns = 1 << 1,
    Scripting = 1 << 2,
    Mcp = 1 << 3,
    All = Version | PlugIns | Scripting | Mcp,
}

[SmartEnum<string>]
public sealed partial class ScriptLanguage {
    public static readonly ScriptLanguage Python3 = new("python3", "script/python3");
    public static readonly ScriptLanguage Python2 = new("python2", "script/python2");
    public static readonly ScriptLanguage CSharp = new("csharp", "script/csharp");

    public string Route { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union MetadataValue(string, long, double, bool) {
    internal Fin<Unit> Validated(int maxStringLength)
        => this switch {
            string text => Fault.Unless(text.Length <= maxStringLength, RhinoReason.OutOfRange, text.Length),
            long => unit,
            double number => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number),
            bool => unit,
            null => Fault.Of(RhinoReason.Invalid, typeof(MetadataValue)),
        };

    internal void WriteTo(Utf8JsonWriter writer, string propertyName) {
        switch (this) {
            case string text:
                writer.WriteString(propertyName, text);
                break;
            case long number:
                writer.WriteNumber(propertyName, number);
                break;
            case double number:
                writer.WriteNumber(propertyName, number);
                break;
            case bool flag:
                writer.WriteBoolean(propertyName, flag);
                break;
        }
    }
}

public sealed class RequestMetadata : IEquatable<RequestMetadata> {
    public const int MaxKeys = 16;
    public const int MaxKeyLength = 40;
    public const int MaxValueLength = 500;
    public const int MaxHeaderLength = 4096;

    private RequestMetadata(Map<string, MetadataValue> fields, string headerValue) => (Fields, HeaderValue) = (fields, headerValue);

    public Map<string, MetadataValue> Fields { get; }

    public string HeaderValue { get; }

    public static Fin<RequestMetadata> From(Seq<(string Key, MetadataValue Value)> entries) {
        Seq<(string Key, MetadataValue Value)> rows = entries.Strict();
        return from count in Fault.Unless(rows.Count is >= 1 and <= MaxKeys, RhinoReason.OutOfRange, rows.Count)
               from unique in Conversions.Unique(rows, static row => row.Key, StringComparer.Ordinal)
               from valid in Calls.Each(unique, static (row, index) => (
                   Fault.Unless(row.Key.Length is >= 1 and <= MaxKeyLength, RhinoReason.OutOfRange, row.Key, index),
                   row.Value.Validated(MaxValueLength))
                   .Apply(static (_, _) => unit).As())
               let map = toMap(unique)
               let encoded = JsonText(map)
               from length in Fault.Unless(encoded.Length <= MaxHeaderLength, RhinoReason.OutOfRange, encoded.Length)
               select new RequestMetadata(map, encoded);

        static string JsonText(Map<string, MetadataValue> map) {
            using MemoryStream buffer = new();
            using (Utf8JsonWriter writer = new(buffer)) {
                writer.WriteStartObject();
                foreach ((string key, MetadataValue value) in map)
                    value.WriteTo(writer, key);
                writer.WriteEndObject();
            }

            return Encoding.UTF8.GetString(buffer.GetBuffer(), 0, checked((int)buffer.Length));
        }
    }

    public Fin<RequestMetadata> With(string key, MetadataValue value)
        => From(toSeq(Fields.AddOrUpdate(key, value).Pairs));

    public bool Equals(RequestMetadata? other) => other is not null && string.Equals(HeaderValue, other.HeaderValue, StringComparison.Ordinal);

    public override bool Equals(object? obj) => obj is RequestMetadata other && Equals(other);

    public override int GetHashCode() => StringComparer.Ordinal.GetHashCode(HeaderValue);

    public override string ToString() => HeaderValue;
}

public sealed record RequestIdentity {
    private RequestIdentity(Guid correlationId) => CorrelationId = correlationId;

    public Guid CorrelationId { get; }

    public Option<string> Candidate { get; init; }

    public Option<RequestMetadata> Metadata { get; init; }

    public Option<TraceLink> Trace { get; init; }

    public Option<Duration> Timeout { get; init; }

    public static RequestIdentity Create(TimeProvider clock) => new(Guid.CreateVersion7(clock.GetUtcNow()));

    public static Fin<RequestIdentity> From(
        Guid correlationId, Option<string> candidate = default, Option<RequestMetadata> metadata = default, Option<TraceLink> trace = default, Option<Duration> timeout = default)
        => (Fault.Unless(correlationId != Guid.Empty, RhinoReason.Invalid, correlationId),
            candidate.Traverse(static value => Fault.Unless(!string.IsNullOrWhiteSpace(value) && value.Length <= RequestMetadata.MaxValueLength, RhinoReason.Invalid, value)).As(),
            timeout.Traverse(static span => Fault.Unless(span > Duration.Zero, RhinoReason.OutOfRange, span)).As())
            .Apply((_, _, _) => new RequestIdentity(correlationId) {
                Candidate = candidate,
                Metadata = metadata,
                Trace = trace,
                Timeout = timeout,
            })
            .As();

    public Fin<RequestMetadata> HeaderMetadata() {
        Map<string, MetadataValue> baseMap = Metadata.Match(static held => held.Fields, static () => []);
        Map<string, MetadataValue> merged = baseMap.AddOrUpdate("request_id", CorrelationId.ToString("D"));
        Map<string, MetadataValue> complete = Candidate.Match(value => merged.AddOrUpdate("candidate", value), () => merged);
        return RequestMetadata.From(toSeq(complete.Pairs));
    }
}

public sealed record ComputeTimings(Map<string, Duration> Metrics) {
    public Option<Duration> Decode => Metric("decode");

    public Option<Duration> Solve => Metric("solve");

    public Option<Duration> Encode => Metric("encode");

    public Option<Duration> Metric(string name)
        => toSeq(Metrics.Pairs)
            .Find(pair => string.Equals(pair.Key, name, StringComparison.OrdinalIgnoreCase))
            .Map(static pair => pair.Value);

    public static Option<ComputeTimings> Parse(string? header)
        => Conversions.Present(header).Bind(static text => {
            Map<string, Duration> metrics = [];
            foreach (string rawEntry in text.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)) {
                string[] parts = rawEntry.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
                if (parts.Length < 2)
                    continue;

                string name = parts[0];
                for (int i = 1; i < parts.Length; i++) {
                    ReadOnlySpan<char> part = parts[i].AsSpan();
                    if (part.StartsWith("dur=", StringComparison.OrdinalIgnoreCase)
                        && double.TryParse(part[4..], NumberStyles.Float, CultureInfo.InvariantCulture, out double milliseconds)
                        && double.IsFinite(milliseconds) && milliseconds >= 0d)
                        metrics = metrics.AddOrUpdate(name, Duration.FromMilliseconds(milliseconds));
                }
            }

            return metrics.IsEmpty ? None : Some(new ComputeTimings(metrics));
        });
}

public sealed record ComputeVersion(Version Rhino, Version Compute, Option<string> GitSha) {
    public static Fin<ComputeVersion> Parse(JsonElement element)
        => (VersionField(element, "rhino"), VersionField(element, "compute"))
            .Apply((rhino, compute) => new ComputeVersion(
                rhino,
                compute,
                element.TryGetProperty("git_sha", out JsonElement sha) && sha.ValueKind is JsonValueKind.String ? Conversions.Present(sha.GetString()) : None))
            .As();

    private static Fin<Version> VersionField(JsonElement element, string property)
        => element.TryGetProperty(property, out JsonElement field) && field.ValueKind is JsonValueKind.String
            && field.GetString() is { Length: > 0 } text && Version.TryParse(text, out Version? parsed)
            ? parsed
            : Fault.Of(RhinoReason.Unreadable, (typeof(ComputeVersion), property));
}

public sealed record ScriptRuntimeInfo(bool Enabled, Option<string> DisabledReason, bool Ready, Option<string> RuntimeError, Map<ScriptLanguage, Option<bool>> Languages) {
    public bool Supports(ScriptLanguage language) => Enabled && Ready && Languages.ContainsKey(language);

    public static Fin<ScriptRuntimeInfo> Parse(JsonElement node) {
        if (node.ValueKind is not JsonValueKind.Object)
            return Fault.Of(RhinoReason.Unreadable, typeof(ScriptRuntimeInfo));

        bool enabled = JsonFields.Bool(node, "enabled").IfNone(false);
        bool ready = string.Equals(JsonFields.String(node, "runtime").IfNone(""), "ready", StringComparison.OrdinalIgnoreCase);
        Map<ScriptLanguage, Option<bool>> languages = [];
        if (node.TryGetProperty("languages", out JsonElement list) && list.ValueKind is JsonValueKind.Array) {
            foreach (JsonElement entry in list.EnumerateArray()) {
                if (JsonFields.String(entry, "name").ValueUnsafe() is { } name && ScriptLanguage.TryGet(name, out ScriptLanguage? language))
                    languages = languages.AddOrUpdate(language, JsonFields.Bool(entry, "started"));
            }
        }

        return new ScriptRuntimeInfo(enabled, JsonFields.String(node, "disabledReason"), ready, JsonFields.String(node, "runtimeError"), languages);
    }
}

public sealed record ProxyStatus(bool Healthy, bool KeyValidated, int ActiveChildren, Option<Duration> IdleSpan, bool CompressionAdvertised);

public sealed record ComputeRequirements {
    public Option<Version> MinimumRhinoVersion { get; init; }

    public Option<Version> MaximumRhinoVersion { get; init; }

    public Option<Version> MinimumComputeVersion { get; init; }

    public ComputeFeatures RequiredFeatures { get; init; } = ComputeFeatures.ProxyHealth;

    public Seq<ScriptLanguage> RequiredLanguages { get; init; }

    public Seq<string> RequiredRhinoPlugIns { get; init; }

    public Seq<string> RequiredGrasshopperPlugIns { get; init; }
}

public sealed record ComputeCapabilities(
    ProxyStatus Proxy,
    Option<ComputeVersion> Version,
    Option<Instant> ServerTime,
    Option<ScriptRuntimeInfo> Scripting,
    Map<string, string> RhinoPlugIns,
    Map<string, string> GrasshopperPlugIns,
    Option<bool> McpEnabled,
    ComputeFeatures Features) {
    public Fin<ComputeCapabilities> Supports(ComputeRequirements requirements) {
        ComputeFeatures missingFeatures = requirements.RequiredFeatures & ~Features;
        Fin<Unit> featureCheck = Fault.Unless(missingFeatures is ComputeFeatures.None, RhinoReason.Unsupported, missingFeatures);
        Fin<Unit> minRhinoCheck = requirements.MinimumRhinoVersion.Traverse(min =>
            Version.ToFin(Fault.Of(RhinoReason.Missing, nameof(Version)))
                .Bind(held => Fault.Unless(held.Rhino >= min, RhinoReason.Mismatched, (Required: min, Actual: held.Rhino)))).As().Map(unit);
        Fin<Unit> maxRhinoCheck = requirements.MaximumRhinoVersion.Traverse(max =>
            Version.ToFin(Fault.Of(RhinoReason.Missing, nameof(Version)))
                .Bind(held => Fault.Unless(held.Rhino <= max, RhinoReason.Mismatched, (Maximum: max, Actual: held.Rhino)))).As().Map(unit);
        Fin<Unit> minComputeCheck = requirements.MinimumComputeVersion.Traverse(min =>
            Version.ToFin(Fault.Of(RhinoReason.Missing, nameof(Version)))
                .Bind(held => Fault.Unless(held.Compute >= min, RhinoReason.Mismatched, (Required: min, Actual: held.Compute)))).As().Map(unit);
        Fin<Unit> languageCheck = requirements.RequiredLanguages
            .Traverse(language => Scripting.ToFin(Fault.Of(RhinoReason.Unsupported, language))
                .Bind(info => Fault.Unless(info.Supports(language), RhinoReason.Unsupported, (language, info.Enabled, info.Ready))))
            .As().Map(unit);
        Fin<Unit> rhinoPlugInCheck = requirements.RequiredRhinoPlugIns
            .Traverse(plugIn => Fault.Unless(toSeq(RhinoPlugIns.Keys).Exists(name => string.Equals(name, plugIn, StringComparison.OrdinalIgnoreCase)), RhinoReason.Missing, plugIn))
            .As().Map(unit);
        Fin<Unit> ghPlugInCheck = requirements.RequiredGrasshopperPlugIns
            .Traverse(plugIn => Fault.Unless(toSeq(GrasshopperPlugIns.Keys).Exists(name => string.Equals(name, plugIn, StringComparison.OrdinalIgnoreCase)), RhinoReason.Missing, plugIn))
            .As().Map(unit);

        return (featureCheck, minRhinoCheck, maxRhinoCheck, minComputeCheck, languageCheck, rhinoPlugInCheck, ghPlugInCheck)
            .Apply((_, _, _, _, _, _, _) => this)
            .As();
    }
}

// --- [JSON_HELPERS] --------------------------------------------------------------------

internal static class JsonFields {
    public static Option<JsonElement> Property(JsonElement node, string name)
        => node.ValueKind is JsonValueKind.Object && node.TryGetProperty(name, out JsonElement value) && value.ValueKind is not JsonValueKind.Null
            ? Some(value.Clone())
            : None;

    public static Option<string> String(JsonElement node, string name)
        => Property(node, name).Bind(static value => value.ValueKind is JsonValueKind.String ? Conversions.Present(value.GetString()) : None);

    public static Option<bool> Bool(JsonElement node, string name)
        => Property(node, name).Bind(static value => value.ValueKind switch {
            JsonValueKind.True => Some(true),
            JsonValueKind.False => Some(false),
            _ => None,
        });

    public static Option<int> Int(JsonElement node, string name)
        => Property(node, name).Bind(static value => value.ValueKind is JsonValueKind.Number && value.TryGetInt32(out int parsed) ? Some(parsed) : None);

    public static Option<double> Double(JsonElement node, string name)
        => Property(node, name).Bind(static value => value.ValueKind is JsonValueKind.Number && value.TryGetDouble(out double parsed) && double.IsFinite(parsed) ? Some(parsed) : None);

    public static Seq<string> Strings(JsonElement node, string name)
        => Property(node, name).Match(
            Some: static array => array.ValueKind is JsonValueKind.Array
                ? toSeq(array.EnumerateArray().Select(static item => item.ValueKind is JsonValueKind.String ? Conversions.Present(item.GetString()) : None)).Somes().Strict()
                : [],
            None: static () => []);

    public static Seq<int> Ints(JsonElement node, string name)
        => Property(node, name).Match(
            Some: static array => array.ValueKind is JsonValueKind.Array
                ? toSeq(array.EnumerateArray().Select(static item => item.ValueKind is JsonValueKind.Number && item.TryGetInt32(out int value) ? Some(value) : None)).Somes().Strict()
                : [],
            None: static () => []);
}
