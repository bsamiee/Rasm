using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CaseReading {
    public string? Benchmark { get; init; }

    public ImmutableSortedDictionary<string, double> Totals {
        get;
        init => field = value.WithComparers(StringComparer.Ordinal);
    } = ImmutableSortedDictionary.Create<string, double>(StringComparer.Ordinal);

    public ImmutableSortedDictionary<string, ImmutableArray<double>> Series {
        get;
        init => field = value.WithComparers(StringComparer.Ordinal);
    } = ImmutableSortedDictionary.Create<string, ImmutableArray<double>>(StringComparer.Ordinal);

    public ImmutableSortedDictionary<string, double> Host {
        get;
        init => field = value.WithComparers(StringComparer.Ordinal);
    } = ImmutableSortedDictionary.Create<string, double>(StringComparer.Ordinal);

    public CaseReading Total(string metric, double value) => this with { Totals = Totals.SetItem(metric, value) };

    public CaseReading Sampled(string series, Seq<double> samples) => this with { Series = Series.SetItem(series, [.. samples]) };

    public CaseReading Placed(string fact, double value) => this with { Host = Host.SetItem(fact, value) };

    public CaseReading Merged(CaseReading launch)
        => new() {
            Totals = Joined(Totals, launch.Totals, double.Max),
            Series = Joined(Series, launch.Series, static (held, next) => held.AddRange(next)),
            Host = Joined(Host, launch.Host, double.Min),
        };

    private static ImmutableSortedDictionary<string, T> Joined<T>(ImmutableSortedDictionary<string, T> held, ImmutableSortedDictionary<string, T> launch, Func<T, T, T> join)
        => launch.Aggregate(held, (joined, entry) => joined.SetItem(entry.Key, joined.TryGetValue(entry.Key, out T? prior) ? join(prior, entry.Value) : entry.Value));

    // --- [CODEC]

    public string Encode() => JsonSerializer.Serialize(this, ReadingJson.Default.CaseReading);

    public static CaseReading Decode(string text)
        => JsonSerializer.Deserialize(text, ReadingJson.Default.CaseReading) ?? throw new InvalidDataException($"Diagnoser handler sent no reading: '{text}'.");
}

internal sealed record SampleEntry(ImmutableSortedDictionary<string, ImmutableArray<double>> Series, ImmutableSortedDictionary<string, double> Host, [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Error);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(bool))]
[JsonSerializable(typeof(CaseReading))]
[JsonSerializable(typeof(ImmutableSortedDictionary<string, SampleEntry>), TypeInfoPropertyName = "SampleFile")]
internal sealed partial class ReadingJson : JsonSerializerContext;
