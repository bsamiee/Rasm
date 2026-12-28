using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

public sealed partial record Gel {
    [Description("Light it lets through, in linear Rec.709")]
    public Vector3 Light => Gamut.StandardRgb.Linear(Color).AsVector3();

    [Description("Gel that lets a light through, in linear Rec.709")]
    public static Gel Of(Vector3 light) => new() { Color = new(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z) };

    [Description("A light as a gel no brighter than white, and what stands behind it")]
    internal static (Gel Gel, float Level) Parted(Vector3 light) {
        float most = float.Max(float.Max(light.X, light.Y), light.Z);
        return most > 0f ? (Of(light / most), most) : (Neutral, 0f);
    }
}

public sealed partial record ReferenceLighting {
    private const float CosineFall = float.Pi * float.Pi / 8f;
    private const float WidestLamp = 1.2217305f;

    [Description("Setup that gives no light, for parts to be added to")]
    public static ReferenceLighting Unlit { get; } = new() { Level = 0f, Highlights = [] };

    // --- [RIGS]

    [Description("Light of a rig as surfaces that face every way show it: a lamp glows where a surface faces it, at the edge where it stands beside the subject and past the edge where it stands behind. Cards stay out")]
    public static ReferenceLighting Of(StudioRig rig) {
        (Gel tint, float level) = Gel.Parted(rig.Sky.Light);
        return Unlit with { Tint = tint, Level = level, Highlights = rig.Lamps.Map(Glow).Strict() };

        static Highlight Glow(StudioLamp lamp) {
            Vector3 toward = lamp.Toward;
            Vector2 side = new(toward.X, toward.Y);
            Vector2 center = 2f * float.AcosPi(float.Clamp(toward.Z, -1f, 1f)) * (side.Length() > 1e-4f ? Vector2.Normalize(side) : Vector2.UnitY);
            float wide = (float)lamp.Size.Radians / float.Pi;
            (Gel gel, float intensity) = Gel.Parted(lamp.Light);
            return new() { CenterAcross = center.X, CenterUp = center.Y, Sharpness = 1f / (1f / CosineFall + 0.5f * wide * wide), Intensity = intensity, Gel = gel };
        }
    }

    [Description("Lamps around a subject that give this light, the brightest as the key. A slope is a wide lamp on its side and the rim a lamp from behind. Slats, dapples and the vignette belong to the picture and stay out")]
    public StudioRig Rig {
        get {
            Vector2 slope = new(GradientAcross, GradientUp);
            Seq<Highlight> glows = toSeq(Highlights.OrderByDescending(static glow => glow.Intensity))
                + Seq(new Highlight { CenterAcross = slope.X / slope.Length(), CenterUp = slope.Y / slope.Length(), Sharpness = 0f, Intensity = slope.Length(), Gel = Tint },
                    new Highlight { CenterUp = 1.55f, Sharpness = CosineFall, Intensity = Rim.Amount, Gel = Rim.Gel });
            return new() {
                Sky = StudioSky.Even with { Level = Level * Seen(Tint), Gel = Tint },
                Lamps = glows.Filter(static glow => glow.Intensity * Seen(glow.Gel) > 0f).Map(static (glow, index) => Lit(glow, index is 0)).Strict(),
                Cards = [],
            };

            static float Seen(Gel gel) => Vector3.Dot(Gamut.StandardRgb.Luminance, gel.Light);

            static StudioLamp Lit(Highlight glow, bool first) {
                Vector2 center = new(glow.CenterAcross, glow.CenterUp);
                float reach = float.Min(center.Length(), 2f);
                Vector2 side = float.SinPi(0.5f * reach) * (center == Vector2.Zero ? center : Vector2.Normalize(center));
                return StudioLamp.Softbox.Placed(new(side, float.CosPi(0.5f * reach))) with {
                    Role = reach > 1f ? StudioRole.Rim : first ? StudioRole.Key : StudioRole.Accent,
                    Stops = float.Log2(glow.Intensity * Seen(glow.Gel)),
                    Gel = glow.Gel,
                    Size = UnitsNet.Angle.FromRadians(float.Clamp(float.Pi * float.Sqrt(float.Max(2f / glow.Sharpness - 2f / CosineFall, 0f)), (float)StudioLamp.Sun.Size.Radians, WidestLamp)),
                };
            }
        }
    }

    // --- [PHOTOGRAPHS]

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
        _across = [.. toSeq(Range(0, columns)).Map(column => (2d * column + 1d) / columns - 1d)];
        _down = [.. toSeq(Range(0, rows)).Map(row => 1d - (2d * row + 1d) / rows)];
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

        (Gel Gel, float Light) Fit(int at) => Gel.Parted(new((float)found.Shares[0][at], (float)found.Shares[1][at], (float)found.Shares[2][at]));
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
        (Gel gel, float intensity) = Gel.Parted(near.Fold(Vector3.Zero, static (sum, cell) => sum + cell.Light) / (float)glow);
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
            : [.. toSeq(Range(0, seen.Length)).Map(shape => toSeq(kept.AsEnumerable().Index()).Find(row => row.Item == shape).Map(row => double.Max(solved[row.Index], 0d)).IfNone(0d))];
    }

    private static Matrix<double> Seen(Matrix<double> down, Matrix<double> plane, Matrix<double> across) => down.TransposeThisAndMultiply(plane).Multiply(across);

    private static double Dot(Matrix<double> first, Matrix<double> second) => first.PointwiseMultiply(second).RowSums().Sum();
}
