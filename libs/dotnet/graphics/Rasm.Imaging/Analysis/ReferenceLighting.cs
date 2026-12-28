using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;
using Thinktecture.Text.Json.Serialization;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCENES]

public sealed record Highlight(Vector2 Center, float Sharpness, float Intensity, Vector3 Color);

public sealed record ReferenceLighting {
    public static FrozenDictionary<string, Vector3> Gels => LightingDocument.Gels;

    public float Level { get; init; } = 0.08f;
    public Vector2 Gradient { get; init; }
    public Vector3 Tint { get; init; } = Vector3.One;
    public Seq<Highlight> Highlights { get; init; }
    public float Rim { get; init; }
    public float Vignette { get; init; }
    public float Blinds { get; init; }
    public int Dapples { get; init; }
}

[SmartEnum<string>]
public sealed partial class ReferenceFamily {
    public static readonly ReferenceFamily Sky = new(nameof(Sky));
    public static readonly ReferenceFamily Studio = new(nameof(Studio));
    public static readonly ReferenceFamily Portrait = new(nameof(Portrait));
    public static readonly ReferenceFamily Cinematic = new(nameof(Cinematic));
    public static readonly ReferenceFamily Environment = new(nameof(Environment));
}

[ValueObject<string>(SkipToString = true)]
[ValidationError<Fault<ImagingReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ReferencePreset {
    public static Seq<ReferencePreset> Items { get; } = LightingDocument.Names(LightingDocument.Scenes).Map(Create).Strict();
    public static ReferencePreset Default => Items[0];

    public ReferenceFamily Family => LightingDocument.Families[_value];
    public ReferenceLighting Lighting => LightingDocument.Lightings[_value];

    public override string ToString() => LightingDocument.Titled(LightingDocument.Scenes, _value);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref string value)
        => validationError = LightingDocument.Lightings.ContainsKey(value) ? null : Fault.Of(ImagingReason.Missing, value);
}

// --- [DRAWS]

public sealed record HighlightArea(Vector2 Across, Vector2 Up, Seq<Vector3> Colors);

public sealed record ReferenceRanges {
    public required Seq<HighlightArea> Areas { get; init; }
    public required Seq<Seq<Seq<int>>> Sets { get; init; }
    public required Vector2 Sharpness { get; init; }
    public required Vector2 Intensity { get; init; }
    public required Seq<Vector3> Tints { get; init; }
    public required Vector2 Level { get; init; }
    public required Vector2 Gradient { get; init; }
    public double RimChance { get; init; }
    public Vector2 Rim { get; init; }
    public double VignetteChance { get; init; }
    public Vector2 Vignette { get; init; }
    public Seq<float> Blinds { get; init; } = [0f];
    public Seq<int> Dapples { get; init; } = [0];

    public ReferenceLighting Drawn(int seed) {
        Xoshiro256StarStar random = new(seed, threadSafe: false);
        return new() {
            Highlights = random.Pick(random.Pick(Sets)).Map(index => Areas[index]).Map(area => new Highlight(
                new(random.Within(area.Across), random.Within(area.Up)), random.Within(Sharpness), random.Within(Intensity), random.Pick(area.Colors))).Strict(),
            Level = random.Within(Level),
            Gradient = new(random.Within(Gradient), random.Within(Gradient)),
            Tint = random.Pick(Tints),
            Rim = random.Chance(RimChance) ? random.Within(Rim) : 0f,
            Vignette = random.Chance(VignetteChance) ? random.Within(Vignette) : 0f,
            Blinds = random.Pick(Blinds),
            Dapples = random.Pick(Dapples),
        };
    }
}

[ValueObject<string>(SkipToString = true)]
[ValidationError<Fault<ImagingReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ReferenceDistribution {
    public static Seq<ReferenceDistribution> Items { get; } = LightingDocument.Names(LightingDocument.Distributions).Map(Create).Strict();

    public ReferenceRanges Ranges => LightingDocument.Ranges[_value];

    public override string ToString() => LightingDocument.Titled(LightingDocument.Distributions, _value);

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref string value)
        => validationError = LightingDocument.Ranges.ContainsKey(value) ? null : Fault.Of(ImagingReason.Missing, value);
}

// --- [DOCUMENT]

file sealed class LanesConverter<T>(Func<ReadOnlySpan<float>, T> made, FrozenDictionary<string, T> named) : JsonConverter<T> where T : struct {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.String ? named[reader.GetString() ?? ""] : made(JsonSerializer.Deserialize<float[]>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => throw new NotSupportedException();
}

internal static class LightingDocument {
    internal const string Scenes = "Reference_scene";
    internal const string Distributions = "distributions";

    private static readonly JsonObject s_document = Embedded();

    internal static FrozenDictionary<string, Vector3> Gels { get; } = Rows<Vector3>("gels", new() {
        Converters = { new LanesConverter<Vector3>(static lanes => new(lanes), FrozenDictionary<string, Vector3>.Empty) },
    });

    private static readonly JsonSerializerOptions s_lit = new() {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = {
            new LanesConverter<Vector2>(static lanes => new(lanes), FrozenDictionary<string, Vector2>.Empty), new LanesConverter<Vector3>(static lanes => new(lanes), Gels),
            new ThinktectureJsonConverterFactory(), new SeqConverterFactory(),
        },
    };

    internal static FrozenDictionary<string, ReferenceLighting> Lightings { get; } = Rows<ReferenceLighting>(Scenes, s_lit);
    internal static FrozenDictionary<string, ReferenceFamily> Families { get; } = Section(Scenes)
        .ToFrozenDictionary(static row => row.Key, static row => row.Value?["family"].Deserialize<ReferenceFamily>(s_lit) ?? throw new MissingManifestResourceException(row.Key), StringComparer.Ordinal);
    internal static FrozenDictionary<string, ReferenceRanges> Ranges { get; } = Rows<ReferenceRanges>(Distributions, s_lit);

    internal static Seq<string> Names(string section) => toSeq(Section(section).Select(static row => row.Key));

    internal static string Titled(string section, string name)
        => Section(section)[name]?["title"]?.GetValue<string>() ?? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name.Replace('_', ' '));

    private static JsonObject Section(string name) => s_document[name]?.AsObject() ?? throw new MissingManifestResourceException(name);

    private static FrozenDictionary<string, T> Rows<T>(string section, JsonSerializerOptions options) where T : notnull
        => Section(section).ToFrozenDictionary(static row => row.Key, row => row.Value.Deserialize<T>(options) ?? throw new MissingManifestResourceException(row.Key), StringComparer.Ordinal);

    private static JsonObject Embedded() {
        using Stream source = typeof(ReferenceLighting).Assembly.GetManifestResourceStream("lighting.json") ?? throw new MissingManifestResourceException("lighting.json");
        return JsonNode.Parse(source)?.AsObject() ?? throw new MissingManifestResourceException("lighting.json");
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class RandomDraws {
    extension(Random random) {
        public float Within(Vector2 range) => (float)ContinuousUniform.Sample(random, range.X, range.Y);

        public bool Chance(double probability) => Bernoulli.Sample(random, probability) is 1;

        public T Pick<T>(Seq<T> items) => items[DiscreteUniform.Sample(random, 0, items.Count - 1)];
    }
}
