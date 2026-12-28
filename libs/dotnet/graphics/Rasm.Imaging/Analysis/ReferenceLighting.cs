using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHTS]

[Description("Color a lamp takes from the gel before it, in linear Rec.709")]
public sealed record Gel(Vector3 Color) {
    public static Seq<(string Title, Gel Gel)> Items { get; } = ReferenceDocument.Looks<Gel>().Map(static look => (look.Title, look.Value)).Strict();
    public static Gel Neutral { get; } = new(Vector3.One);

    [Description("Light it lets through, in linear Rec.709")][JsonIgnore] public Vector3 Light => Color;

    [Description("Gel that lets a light through, in linear Rec.709")]
    public static Gel Of(Vector3 light) => new(light);
}

[Description("Glow of one lamp. Its center runs from -1 at the left and lower edges of the frame to 1 at the right and upper")]
public sealed record Highlight(Vector2 Center, [property: Range(0f, 1024f)] float Sharpness, [property: Range(0f, float.MaxValue)] float Intensity, Gel Gel) {
    public static Highlight Default { get; } = ReferenceDocument.Default<Highlight>();
}

[Description("Glow that rises toward the edges from a distance to the middle, 1 at the nearest edge")]
public sealed record Rim([property: Range(0f, float.MaxValue)] float Amount, [property: Range(0f, 1.5f)] float Radius, [property: Range(0f, 16f)] float Falloff, Gel Gel) {
    public static Rim Default { get; } = ReferenceDocument.Default<Rim>();
}

[Description("Shadows of the slats of a blind, with the light left behind a slat")]
public sealed record Blinds([property: Range(0f, 1024f)] float Slats, [property: Range(0f, 1f)] float Shade) {
    public static Blinds Default { get; } = ReferenceDocument.Default<Blinds>();
}

[Description("Spots of light through leaves or off water. Each spread is what the last spot has over the first")]
public sealed record Dapples(
    [property: Range(0, 256)] int Count, uint Seed, [property: Range(0f, 1024f)] float Sharpness, [property: Range(0f, 1024f)] float SharpnessSpread,
    [property: Range(0f, float.MaxValue)] float Intensity, [property: Range(0f, float.MaxValue)] float IntensitySpread) {
    public static Dapples Default { get; } = ReferenceDocument.Default<Dapples>();
}

// --- [SETUPS]

[Description("Light of a scene as a picture without a subject")]
public sealed record ReferenceLighting {
    public required Gel Tint { get; init; }
    public float Level { get; init; }
    public Vector2 Gradient { get; init; }
    [Range(0f, 1f)] public float Vignette { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] public Option<Rim> Rim { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] public Option<Blinds> Blinds { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] public Option<Dapples> Dapples { get; init; }
    public Seq<Highlight> Highlights { get; init; }

    [Description("Form a saved setup takes in every host. A gel, or a part of the setup, can also stand there by the name of a stock one")]
    public static JsonTypeInfo<ReferenceLighting> Json { get; } = (JsonTypeInfo<ReferenceLighting>)ReferenceDocument.Options.GetTypeInfo(typeof(ReferenceLighting));

    [Description("Setup with the light of a photograph: the even light, and as many lamps as change the picture by more than a trace. A sun or a bare bulb comes first, with all the light it gives")]
    public static Fin<ReferenceLighting> Of(PixelFrame photograph, PictureRegion region, int lamps = 3)
        => from asked in Fault.Unless(lamps is >= 0 and <= 16, ImagingReason.Range, lamps)
           from swatch in region.Swatch(photograph, shortSide: 32)
           from covered in Fault.Unless(toSeq(Range(0, swatch.Size.Width * swatch.Size.Height)).Exists(cell => swatch[cell].W > 0f), ImagingReason.NoSamples, swatch.Size)
           select new LightFit(swatch).Setup(lamps);
}

[SmartEnum<string>]
public sealed partial class ReferenceFamily {
    public static readonly ReferenceFamily Studio = new(nameof(Studio));
    public static readonly ReferenceFamily Sky = new(nameof(Sky));
    public static readonly ReferenceFamily Portrait = new(nameof(Portrait));
    public static readonly ReferenceFamily Cinematic = new(nameof(Cinematic));
    public static readonly ReferenceFamily Environment = new(nameof(Environment));
}

public sealed record ReferencePreset(string Title, ReferenceFamily Family, ReferenceLighting Lighting) {
    public static Seq<ReferencePreset> Items { get; } = ReferenceDocument.Looks<ReferenceLighting>()
        .Map(static look => new ReferencePreset(look.Title, ReferenceFamily.Get(ReferenceDocument.About(look.Stated, "family")), look.Value)).Strict();
}

// --- [DRAWS]

[Description("Part of the frame a lamp falls in, least and most across and up, with its gels as likely as one another")]
public sealed record HighlightArea(Vector2 Across, Vector2 Up, Seq<Gel> Gels);

[Description("Areas that hold a lamp in one picture, counted from 1, and the chance of this set against the others")]
public sealed record HighlightSet(float Share, Seq<int> Areas);

[Description("Ranges a seed draws a setup from, each a least and a most")]
public sealed record ReferenceDistribution {
    public static Seq<(string Title, ReferenceDistribution Ranges)> Items { get; } =
        ReferenceDocument.Looks<ReferenceDistribution>().Map(static look => (look.Title, look.Value)).Strict();

    public required Seq<HighlightArea> Areas { get; init; }
    public required Seq<HighlightSet> Sets { get; init; }
    public required Seq<Gel> Tints { get; init; }
    public required Vector2 Sharpness { get; init; }
    public required Vector2 Intensity { get; init; }
    public required Vector2 Level { get; init; }
    public required Vector2 Gradient { get; init; }
    public Vector2 Rim { get; init; }
    public Vector2 Vignette { get; init; }
    public Seq<Blinds> Blinds { get; init; }
    public Seq<Dapples> Dapples { get; init; }
    [Range(0f, 1f)] public float RimChance { get; init; }
    [Range(0f, 1f)] public float VignetteChance { get; init; }
    [Range(0f, 1f)] public float BlindsChance { get; init; }
    [Range(0f, 1f)] public float DapplesChance { get; init; }

    [Description("Setup of a seed, the same in every host. Each choice has a draw of its own, so a changed range leaves the others as they fell")]
    public ReferenceLighting Drawn(uint seed) {
        uint key = ShadingTypes.mixed_word(seed);
        double reached = (double)Unit(0u) * Sets.Sum(static set => set.Share);
        return new() {
            Tint = Pick(Tints, 1u),
            Level = Within(Level, 2u),
            Gradient = new(Within(Gradient, 3u), Within(Gradient, 4u)),
            Rim = Unit(5u) < RimChance ? Some(Analysis.Rim.Default with { Amount = Within(Rim, 6u) }) : None,
            Vignette = Unit(7u) < VignetteChance ? Within(Vignette, 8u) : 0f,
            Blinds = Unit(9u) < BlindsChance ? Some(Pick(Blinds, 10u)) : None,
            Dapples = Unit(11u) < DapplesChance ? Some(Pick(Dapples, 12u) with { Seed = seed }) : None,
            Highlights = Sets.Zip(Sets.Scan(0f, static (sum, set) => sum + set.Share).Tail).Find(row => row.Item2 > reached).Map(static row => row.Item1.Areas).IfNone([])
                .Map((area, lamp) => Lamp(Areas[area - 1], 16u + 8u * (uint)lamp)).Strict(),
        };

        uint Word(uint at) => ShadingTypes.mixed_word(unchecked(key + at));

        float Unit(uint at) => float.ScaleB(Word(at) >> 8, -24);

        float Within(Vector2 range, uint at) => float.Lerp(range.X, range.Y, Unit(at));

        T Pick<T>(Seq<T> items, uint at) => items[(int)((ulong)Word(at) * (uint)items.Count >> 32)];

        Highlight Lamp(HighlightArea area, uint at)
            => new(new(Within(area.Across, at), Within(area.Up, at + 1u)), Within(Sharpness, at + 2u), Within(Intensity, at + 3u), Pick(area.Gels, at + 4u));
    }
}

// --- [DOCUMENT]

file sealed class LanesConverter<T> : JsonConverter<T> where T : unmanaged {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<float[]>(ref reader, options) is { } lanes && lanes.Length * sizeof(float) == Unsafe.SizeOf<T>()
            ? MemoryMarshal.Read<T>(MemoryMarshal.AsBytes<float>(lanes))
            : throw new JsonException($"Expected {Unsafe.SizeOf<T>() / sizeof(float)} numbers");

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, MemoryMarshal.Cast<T, float>(new ReadOnlySpan<T>(in value)).ToArray(), options);
}

file sealed class LookConverter<T>(JsonSerializerOptions members) : JsonConverter<T> where T : class {
    private static readonly FrozenSet<string> s_about = ["base", "family", "name", "source", "synonyms", "title"];

    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => Whole(JsonNode.Parse(ref reader)).Deserialize<T>(members) ?? throw new JsonException(typeof(T).Name);

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, value, members);

    private static JsonObject Whole(JsonNode? look) {
        JsonObject own = look as JsonObject ?? new JsonObject { ["base"] = look?.DeepClone() };
        JsonObject held = own["base"] is { } standing ? Whole(ReferenceDocument.Look<T>(standing.GetValue<string>())) : [];
        return own.Where(static member => !s_about.Contains(member.Key)).Aggregate(held, static (sum, member) => {
            sum[member.Key] = member.Value?.DeepClone();
            return sum;
        });
    }
}

internal static class ReferenceDocument {
    private static readonly JsonObject s_document = Embedded();

    private static readonly JsonSerializerOptions s_gels = With<Gel>(new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        TypeInfoResolver = new DefaultJsonTypeInfoResolver(),
        Converters = { new LanesConverter<Vector2>(), new LanesConverter<Vector3>(), new OptionConverterFactory(), new SeqConverterFactory() },
    });

    internal static JsonSerializerOptions Options { get; } =
        With<ReferenceDistribution>(With<ReferenceLighting>(With<Dapples>(With<Blinds>(With<Rim>(With<Highlight>(s_gels))))));

    internal static Seq<(string Title, JsonNode? Stated, T Value)> Looks<T>() where T : class
        => toSeq(Record<T>()).Map(static look => (
            look.Value?["title"]?.GetValue<string>() ?? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(look.Key.Replace('_', ' ')), look.Value,
            look.Value.Deserialize<T>(Options) ?? throw new MissingManifestResourceException(look.Key)));

    internal static T Default<T>() where T : class => Looks<T>()[0].Value;

    internal static JsonNode Look<T>(string name) => Record<T>()[name] ?? throw new JsonException($"{name} is no {typeof(T).Name}");

    internal static string About(JsonNode? look, string fact) => look?[fact]?.GetValue<string>() ?? throw new MissingManifestResourceException(fact);

    private static JsonObject Record<T>()
        => s_document[$"imaging_{JsonNamingPolicy.SnakeCaseLower.ConvertName(typeof(T).Name)}"]?.AsObject() ?? throw new MissingManifestResourceException(typeof(T).Name);

    private static JsonSerializerOptions With<T>(JsonSerializerOptions members) where T : class {
        JsonSerializerOptions held = new(members);
        held.Converters.Insert(0, new LookConverter<T>(members));
        return held;
    }

    private static JsonObject Embedded() {
        using Stream source = typeof(ReferenceLighting).Assembly.GetManifestResourceStream("reference_lighting.json") ?? throw new MissingManifestResourceException("reference_lighting.json");
        return JsonNode.Parse(source)?.AsObject() ?? throw new MissingManifestResourceException("reference_lighting.json");
    }
}

internal sealed class LightFit {
    private readonly record struct Glow(int Scale, int Row, int Column);

    private sealed record Scale(double Sharpness, Matrix<double> Down, Matrix<double> Across, Matrix<double> Power);

    private sealed record Fitted(Arr<Glow> Glows, Seq<double[]> Shares, Seq<Matrix<double>> Left, double Error);

    private readonly record struct Glare(Vector2 At, Vector3 Light) {
        internal float Level => Vector3.Dot(Gamut.StandardRgb.Luminance, Light);
    }

    private const double Outshining = 16d;
    private const float Reach = 0.3f;
    private const int Settling = 16;
    private const double Trace = 0.02d;
    private const int Sweeps = 4;

    private readonly double[] _across;
    private readonly double[] _down;
    private readonly Matrix<double> _covered;
    private readonly Seq<Glare> _glare;
    private readonly double _trace;
    private readonly Seq<Matrix<double>> _light;
    private readonly Matrix<double> _weight;
    private readonly Seq<Scale> _scales;

    internal LightFit(PixelFrame swatch) {
        (int rows, int columns) = (swatch.Size.Height, swatch.Size.Width);
        Matrix<double> level = Cells(static cell => Vector3.Dot(Gamut.StandardRgb.Luminance, Light(cell)));
        _covered = Cells(static cell => cell.W);
        double cover = _covered.RowSums().Sum();
        double lit = Dot(level, _covered);
        double usual = toSeq(Range(0, Settling)).Fold(lit / cover, (held, _) => Dot(level.PointwiseMinimum(Outshining * held), _covered) / cover);
        double most = Outshining * usual;
        _trace = Trace * lit;
        _across = [.. Range(0, columns).Map(column => (2d * column + 1d) / columns - 1d)];
        _down = [.. Range(0, rows).Map(row => 1d - (2d * row + 1d) / rows)];
        _glare = toSeq(level.EnumerateIndexed().Where(cell => cell.Item3 > most && _covered[cell.Item1, cell.Item2] > 0d)).Map(cell => new Glare(
            Place(cell.Item1, cell.Item2),
            Light(swatch[cell.Item1 * columns + cell.Item2]) * (float)((1d - most / cell.Item3) * _covered[cell.Item1, cell.Item2]))).Strict();
        Matrix<double> kept = level.Map(at => at > most ? most / at : 1d, Zeros.Include);
        _light = Seq(0, 1, 2).Map(lane => Cells(cell => Light(cell)[lane]).PointwiseMultiply(kept)).Strict();
        _weight = _covered.PointwiseDivide((level.PointwiseMinimum(most) + double.Max(usual, double.Exp2(-30))).PointwisePower(2d));
        double whole = _weight.RowSums().Sum();
        _scales = toSeq(Range(0, 19)).Map(step => {
            double sharpness = double.Exp2(0.5d * step - 3d);
            (Matrix<double> down, Matrix<double> across) = (Falling(_down, sharpness), Falling(_across, sharpness));
            Matrix<double> power = Seen(down.PointwisePower(2d), _weight, across.PointwisePower(2d)) - Seen(down, _weight, across).PointwisePower(2d) / whole;
            return new Scale(sharpness, down, across, power.PointwiseMaximum(1e-6d * whole));
        }).Strict();

        Matrix<double> Cells(Func<Vector4, double> read) => Matrix<double>.Build.Dense(rows, columns, (row, column) => read(swatch[row * columns + column]));

        static Vector3 Light(Vector4 cell) => Vector3.MinNumber(Vector3.MaxNumber(cell.AsVector3(), Vector3.Zero), new Vector3((float)Half.MaxValue));

        static Matrix<double> Falling(double[] places, double sharpness)
            => Matrix<double>.Build.Dense(places.Length, places.Length, (at, center) => double.Exp(-sharpness * (places[at] - places[center]) * (places[at] - places[center])));
    }

    internal ReferenceLighting Setup(int lamps) {
        Seq<Highlight> suns = Suns(_glare, lamps);
        Fitted even = Solved([]);
        Fitted found = Lit(even, lamps - suns.Count, Trace * even.Error);
        (Gel tint, float level) = Fit(0);
        return new() {
            Tint = tint,
            Level = level,
            Highlights = (suns + toSeq(found.Glows.AsEnumerable().Index()).Map(row => {
                (Gel gel, float intensity) = Fit(row.Index + 1);
                return new Highlight(Place(row.Item.Row, row.Item.Column), (float)_scales[row.Item.Scale].Sharpness, intensity, gel);
            }).Filter(static lamp => lamp.Intensity > 0f)).Strict(),
        };

        (Gel Gel, float Light) Fit(int at) => Colored(new((float)found.Shares[0][at], (float)found.Shares[1][at], (float)found.Shares[2][at]));
    }

    private static (Gel Gel, float Light) Colored(Vector3 light) {
        float most = float.Max(float.Max(light.X, light.Y), light.Z);
        return most > 0f ? (new Gel(light / most), most) : (Gel.Neutral, 0f);
    }

    private Vector2 Place(int row, int column) => new((float)_across[column], (float)_down[row]);

    // --- [SUNS]

    private Seq<Highlight> Suns(Seq<Glare> glare, int lamps) {
        if (lamps is 0 || glare.IsEmpty)
            return [];

        Glare peak = glare.MaxBy(static cell => cell.Level);
        (Seq<Glare> near, Seq<Glare> far) = glare.Partition(cell => Vector2.Distance(cell.At, peak.At) < Reach);
        float level = near.Sum(static cell => cell.Level);
        if (level <= _trace)
            return Suns(far, lamps);

        Vector2 center = near.Fold(Vector2.Zero, static (sum, cell) => sum + cell.Level * cell.At) / level;
        float spread = near.Sum(cell => cell.Level * Vector2.DistanceSquared(cell.At, center)) / level;
        float sharpness = 1f / float.Max(spread, 1f / (float)_scales[_scales.Count - 1].Sharpness);
        double glow = Dot(_covered, Matrix<double>.Build.Dense(_down.Length, _across.Length,
            (row, column) => double.Exp(-sharpness * Vector2.DistanceSquared(Place(row, column), center))));
        (Gel gel, float intensity) = Colored(near.Fold(Vector3.Zero, static (sum, cell) => sum + cell.Light) / (float)glow);
        return new Highlight(center, sharpness, intensity, gel).Cons(Suns(far, lamps - 1));
    }

    // --- [LAMPS]

    private Fitted Lit(Fitted held, int lamps, double trace) {
        Fitted next = lamps > 0 && held.Error > 0d ? Settled(Solved(held.Glows.Add(Brightest(held))), Sweeps) : held;
        return held.Error - next.Error > trace ? Lit(next, lamps - 1, trace) : held;
    }

    private Fitted Settled(Fitted held, int sweeps) {
        Fitted next = toSeq(Range(0, held.Glows.Count)).Fold(held, (fit, lamp) => Solved(fit.Glows.SetItem(lamp, Brightest(Solved(fit.Glows.RemoveAt(lamp))))));
        return sweeps is 1 || next.Glows == held.Glows ? next : Settled(next, sweeps - 1);
    }

    private Glow Brightest(Fitted held)
        => toSeq(_scales.AsEnumerable().Index()).Map(row => {
            Matrix<double> gain = held.Left
                .Map(plane => Seen(row.Item.Down, plane.PointwiseMultiply(_weight), row.Item.Across).PointwiseMaximum(0d).PointwisePower(2d))
                .AsEnumerable().Aggregate(static (sum, lane) => sum + lane)
                .PointwiseDivide(row.Item.Power);
            (int down, int across, double most) = gain.EnumerateIndexed().MaxBy(static cell => cell.Item3);
            return (Glow: new Glow(row.Index, down, across), Gain: most);
        }).MaxBy(static found => found.Gain).Glow;

    // --- [LIGHT]

    private Fitted Solved(Arr<Glow> glows) {
        Seq<Matrix<double>> shapes = (Matrix<double>.Build.Dense(_down.Length, _across.Length, 1d)
            .Cons(toSeq(glows).Map(glow => _scales[glow.Scale].Down.Column(glow.Row).OuterProduct(_scales[glow.Scale].Across.Column(glow.Column))))).Strict();
        Seq<Matrix<double>> weighted = shapes.Map(shape => shape.PointwiseMultiply(_weight)).Strict();
        Matrix<double> shared = Matrix<double>.Build.Dense(shapes.Count, shapes.Count, (row, column) => Dot(weighted[row], shapes[column]));
        Matrix<double> steadied = shared + Matrix<double>.Build.DiagonalIdentity(shapes.Count) * (1e-9d * shared[0, 0]);
        Seq<double[]> shares = _light.Map(plane => Shared(steadied, [.. weighted.Map(shape => Dot(shape, plane))], toSeq(Range(0, shapes.Count)))).Strict();
        Seq<Matrix<double>> left = _light.Zip(shares).Map(row => toSeq(shapes.AsEnumerable().Index()).Fold(row.Item1, (plane, shape) => plane - shape.Item * row.Item2[shape.Index])).Strict();
        return new(glows, shares, left, left.Sum(plane => Dot(plane.PointwiseMultiply(_weight), plane)));
    }

    private static double[] Shared(Matrix<double> shared, double[] seen, Seq<int> kept) {
        double[] solved = Matrix<double>.Build.Dense(kept.Count, kept.Count, (row, column) => shared[kept[row], kept[column]]).Cholesky()
            .Solve(Matrix<double>.Build.Dense(kept.Count, 1, (row, _) => seen[kept[row]])).Column(0).ToArray();
        int least = Range(0, kept.Count).AsEnumerable().MinBy(row => solved[row]);
        return solved[least] < 0d && kept.Count > 1
            ? Shared(shared, seen, kept.Filter(shape => shape != kept[least]).Strict())
            : [.. Range(0, seen.Length).Map(shape => toSeq(kept.AsEnumerable().Index()).Find(row => row.Item == shape).Map(row => double.Max(solved[row.Index], 0d)).IfNone(0d))];
    }

    private static Matrix<double> Seen(Matrix<double> down, Matrix<double> plane, Matrix<double> across) => down.TransposeThisAndMultiply(plane).Multiply(across);

    private static double Dot(Matrix<double> first, Matrix<double> second) => first.PointwiseMultiply(second).RowSums().Sum();
}
