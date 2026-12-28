using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

public sealed partial record Gel {
    [Description("Light it lets through, in linear Rec.709")][JsonIgnore] public Vector3 Light => Gamut.StandardRgb.Linear(Color).AsVector3();

    [Description("Gel that lets a light through, in linear Rec.709")]
    public static Gel Of(Vector3 light) => new() { Color = new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z) };
}

public sealed partial record ReferenceLighting {
    [Description("Setup that gives no light, for parts to be added to")]
    public static ReferenceLighting Unlit { get; } = new() { Level = 0f, Highlights = [] };

    [Description("Form a saved setup takes in every host. A gel, or a part of the setup, can also stand there by the key of a stock one")]
    public static JsonTypeInfo<ReferenceLighting> Json => SetupJson.Info;

    [Description("Setup with the light of a photograph: the even light, and as many lamps as change the picture by more than a trace. A sun or a bare bulb comes first, with all the light it gives")]
    public static Fin<ReferenceLighting> Of(PixelFrame photograph, PictureRegion region, int lamps = 3)
        => from asked in Fault.Unless(lamps is >= 0 and <= 16, ImagingReason.Range, lamps)
           from swatch in region.Swatch(photograph, shortSide: 32)
           from covered in Fault.Unless(toSeq(Range(0, swatch.Size.Width * swatch.Size.Height)).Exists(cell => swatch[cell].W > 0f), ImagingReason.NoSamples, swatch.Size)
           select new LightFit(swatch).Setup(lamps);
}

public sealed partial record ReferenceDistribution {
    [Description("Setup of a seed, the same in every host. Each choice has a draw of its own, so a changed range leaves the others as they fell")]
    public ReferenceLighting Drawn(uint seed) {
        uint key = ShadingTypes.mixed_word(seed);
        double reached = (double)Unit(0u) * Sets.Sum(static set => set.Share);
        ReferenceLighting unlit = ReferenceLighting.Unlit;
        return unlit with {
            Tint = Pick(Tints, 1u),
            Level = Within(LevelLeast, LevelMost, 2u),
            GradientAcross = Within(GradientLeast, GradientMost, 3u),
            GradientUp = Within(GradientLeast, GradientMost, 4u),
            Rim = Unit(5u) < RimChance ? Rim.Default with { Amount = Within(RimLeast, RimMost, 6u) } : unlit.Rim,
            Vignette = Unit(7u) < VignetteChance ? Within(VignetteLeast, VignetteMost, 8u) : 0f,
            Blinds = Unit(9u) < BlindsChance ? Pick(Blinds, 10u) : unlit.Blinds,
            Dapples = Unit(11u) < DapplesChance ? Pick(Dapples, 12u) with { Seed = seed } : unlit.Dapples,
            Highlights = Sets.Zip(Sets.Scan(0f, static (sum, set) => sum + set.Share).Tail).Find(row => row.Item2 > reached).Map(static row => row.Item1.Areas).IfNone([])
                .Filter(static area => area > 0).Map((area, lamp) => Lamp(Areas[area - 1], 16u + 8u * (uint)lamp)).Strict(),
        };

        uint Word(uint at) => ShadingTypes.mixed_word(unchecked(key + at));

        float Unit(uint at) => float.ScaleB(Word(at) >> 8, -24);

        float Within(float least, float most, uint at) => float.Lerp(least, most, Unit(at));

        T Pick<T>(Seq<T> items, uint at) => items[(int)((ulong)Word(at) * (uint)items.Count >> 32)];

        Highlight Lamp(HighlightArea area, uint at)
            => new() {
                CenterAcross = Within(area.AcrossLeast, area.AcrossMost, at), CenterUp = Within(area.UpLeast, area.UpMost, at + 1u),
                Sharpness = Within(SharpnessLeast, SharpnessMost, at + 2u), Intensity = Within(IntensityLeast, IntensityMost, at + 3u), Gel = Pick(area.Gels, at + 4u),
            };
    }
}

// --- [JSON]

file sealed class LinearColorConverter : JsonConverter<Unicolour> {
    public override Unicolour Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var red, var green, var blue]
            ? new Unicolour(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, red, green, blue)
            : throw new JsonException("A color holds linear red, green and blue");

    public override void Write(Utf8JsonWriter writer, Unicolour value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, value.ConvertToConfiguration(Gamut.StandardRgb.Configuration).RgbLinear.Triplet.ToArray(), options);
}

file sealed class StockConverter<T>(Seq<Preset<T>> stock, JsonSerializerOptions members) : JsonConverter<T> where T : class {
    private static readonly FrozenSet<string> s_about = ["base", "family", "name", "source", "synonyms", "title"];

    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => Whole(JsonNode.Parse(ref reader)).Deserialize<T>(members) ?? throw new JsonException(typeof(T).Name);

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) => JsonSerializer.Serialize(writer, value, members);

    private JsonObject Whole(JsonNode? stated) {
        JsonObject own = stated as JsonObject ?? new JsonObject { ["base"] = stated?.DeepClone() };
        JsonObject held = own["base"] is { } standing ? Stock(standing.GetValue<string>()) : [];
        return own.Where(static member => !s_about.Contains(member.Key)).Aggregate(held, static (sum, member) => {
            sum[member.Key] = member.Value?.DeepClone();
            return sum;
        });
    }

    private JsonObject Stock(string key)
        => stock.Find(preset => string.Equals(preset.Key, key, StringComparison.Ordinal)).Bind(preset => Optional(JsonSerializer.SerializeToNode(preset.Value, members)?.AsObject()))
            .IfNone(() => throw new JsonException($"{key} is no {typeof(T).Name}"));
}

file static class SetupJson {
    private const string Across = "_across";

    internal static JsonTypeInfo<ReferenceLighting> Info { get; } = (JsonTypeInfo<ReferenceLighting>)With(ReferenceLighting.Presets,
        With(Dapples.Presets, With(Blinds.Presets, With(Rim.Presets, With(Highlight.Presets, With(Gel.Presets, new JsonSerializerOptions(JsonSerializerOptions.Strict) {
            PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
            TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { Paired, Stated } },
            Converters = { new LinearColorConverter(), new SeqConverterFactory() },
        })))))).GetTypeInfo(typeof(ReferenceLighting));

    private static JsonSerializerOptions With<T>(Seq<Preset<T>> stock, JsonSerializerOptions members) where T : class {
        JsonSerializerOptions held = new(members);
        held.Converters.Insert(0, new StockConverter<T>(stock, members));
        return held;
    }

    [Description("Writes a place or a slope as one list, across and up")]
    private static void Paired(JsonTypeInfo info)
        => toSeq(info.Properties).Filter(static property => property.Name.EndsWith(Across, StringComparison.Ordinal)).Strict().Iter(across => {
            string name = across.Name[..^Across.Length];
            JsonPropertyInfo up = info.Properties.Single(property => string.Equals(property.Name, $"{name}_up", StringComparison.Ordinal));
            JsonPropertyInfo pair = info.CreateJsonPropertyInfo(typeof(float[]), name);
            pair.Get = held => new[] { across.Get?.Invoke(held), up.Get?.Invoke(held) }.OfType<float>().ToArray();
            pair.Set = (held, value) => {
                (float first, float second) = value is float[] and [var least, var most] ? (least, most) : throw new JsonException($"{name} holds two numbers");
                across.Set?.Invoke(held, first);
                up.Set?.Invoke(held, second);
            };
            info.Properties[info.Properties.IndexOf(across)] = pair;
            info.Properties.Remove(up);
        });

    [Description("Asks a part for all it holds, and a setup for its tint alone, as what a setup leaves out gives no light")]
    private static void Stated(JsonTypeInfo info) {
        bool setup = info.Type == typeof(ReferenceLighting) && info.Kind is JsonTypeInfoKind.Object;
        toSeq(info.Properties).Filter(property => property.Set is not null && (!setup || property.Name is "tint")).Iter(static property => property.IsRequired = true);
        if (setup) {
            info.CreateObject = static () => ReferenceLighting.Unlit with { };
            toSeq(info.Properties).Filter(static property => !property.IsRequired && property.Get is not null).Iter(static property =>
                property.ShouldSerialize = (_, value) => value is ValueType || !Equals(value, property.Get?.Invoke(ReferenceLighting.Unlit)));
        }
    }
}

// --- [FITTING]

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
        return ReferenceLighting.Unlit with {
            Tint = tint,
            Level = level,
            Highlights = (suns + toSeq(found.Glows.AsEnumerable().Index()).Map(row => {
                (Gel gel, float intensity) = Fit(row.Index + 1);
                return Lamp(Place(row.Item.Row, row.Item.Column), (float)_scales[row.Item.Scale].Sharpness, intensity, gel);
            }).Filter(static lamp => lamp.Intensity > 0f)).Strict(),
        };

        (Gel Gel, float Light) Fit(int at) => Colored(new((float)found.Shares[0][at], (float)found.Shares[1][at], (float)found.Shares[2][at]));
    }

    private static (Gel Gel, float Light) Colored(Vector3 light) {
        float most = float.Max(float.Max(light.X, light.Y), light.Z);
        return most > 0f ? (Gel.Of(light / most), most) : (Gel.Neutral, 0f);
    }

    private static Highlight Lamp(Vector2 center, float sharpness, float intensity, Gel gel)
        => new() { CenterAcross = center.X, CenterUp = center.Y, Sharpness = sharpness, Intensity = intensity, Gel = gel };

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
        return Lamp(center, sharpness, intensity, gel).Cons(Suns(far, lamps - 1));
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
