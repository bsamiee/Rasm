using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using MathNet.Numerics.LinearAlgebra.Double;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SETUPS]

public sealed record ReferencePicture(LightingSetup Lighting) : PictureGenerator;

public sealed partial record LightRigDistribution {
    public LightingSetup Drawn(uint seed) {
        uint key = ShadingTypes.shading_mixed_word(seed);
        double reached = (double)Unit(0u) * Sets.Sum(static set => set.Share);
        Vector3 tint = Pick(Tints, 1u).Light;
        float held = Vector3.Dot(Gamut.StandardRgb.Luminance, tint);
        LightingSetup lit = LightingSetup.Lit((Within(LevelLeast, LevelMost, 2u) * tint,
            Sets.Zip(Sets.Scan(0f, static (sum, set) => sum + set.Share).Tail).Find(row => row.Second > reached).Map(static row => row.First.Areas).IfNone([])
                .Filter(static area => area > 0).Map((area, lamp) => Lamp(Areas[area - 1], 16u + 8u * (uint)lamp)).Strict()));
        return lit with {
            GradientAcross = held * Within(GradientLeast, GradientMost, 3u),
            GradientUp = held * Within(GradientLeast, GradientMost, 4u),
            Rim = Unit(5u) < RimChance ? LightRim.Edge with { Amount = Within(RimLeast, RimMost, 6u) } : lit.Rim,
            Vignette = Unit(7u) < VignetteChance ? Within(VignetteLeast, VignetteMost, 8u) : 0f,
            Blinds = Unit(9u) < BlindsChance ? Pick(Blinds, 10u) : lit.Blinds,
            Dapples = Unit(11u) < DapplesChance ? Dappled(Pick(Dapples, 12u)) : lit.Dapples,
        };

        LightDapples Dappled(LightDapples spots) => spots with { Seed = seed, Intensity = held * spots.Intensity, IntensitySpread = held * spots.IntensitySpread };

        uint Word(uint at) => ShadingTypes.shading_mixed_word(unchecked(key + at));

        float Unit(uint at) => float.ScaleB(Word(at) >> 8, -24);

        float Within(float least, float most, uint at) => float.Lerp(least, most, Unit(at));

        T Pick<T>(Seq<T> items, uint at) => items[(int)((ulong)Word(at) * (uint)items.Count >> 32)];

        (Vector2 Center, float Sharpness, Vector3 Light) Lamp(LightRigArea area, uint at)
            => (new(Within(area.AcrossLeast, area.AcrossMost, at), Within(area.UpLeast, area.UpMost, at + 1u)),
                Within(SharpnessLeast, SharpnessMost, at + 2u), Within(IntensityLeast, IntensityMost, at + 3u) * Pick(area.Gels, at + 4u).Light);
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

    private readonly double[] _across;
    private readonly double[] _down;
    private readonly Matrix<double> _covered;
    private readonly Seq<Glare> _glare;
    private readonly double _lit;
    private readonly Seq<Matrix<double>> _light;
    private readonly Matrix<double> _weight;
    private readonly Seq<Scale> _scales;

    internal LightFit(PixelFrame swatch, double contrast) {
        (int rows, int columns) = (swatch.Size.Height, swatch.Size.Width);
        Matrix<double> level = Cells(static cell => Vector3.Dot(Gamut.StandardRgb.Luminance, Light(cell)));
        _covered = Cells(static cell => cell.W);
        double cover = _covered.RowSums().Sum();
        _lit = Dot(level, _covered);
        double most = toSeq(level.EnumerateIndexed().OrderBy(static cell => cell.Item3))
            .Scan((Light: 0d, Weight: 0d), (sum, cell) => {
                double weight = _covered[cell.Item1, cell.Item2];
                return (Light: sum.Light + weight * cell.Item3, Weight: sum.Weight + weight);
            })
            .Map(sum => (sum.Light, Excess: cover / contrast - (cover - sum.Weight)))
            .Filter(static sum => sum.Excess > 0d)
            .Map(static sum => sum.Light / sum.Excess).Min(_lit * contrast / cover);
        _across = [.. toSeq(Range(0, columns)).Map(column => (2d * column + 1d) / columns - 1d)];
        _down = [.. toSeq(Range(0, rows)).Map(row => 1d - (2d * row + 1d) / rows)];
        _glare = toSeq(level.EnumerateIndexed().Where(cell => cell.Item3 > most && _covered[cell.Item1, cell.Item2] > 0d)).Map(cell => new Glare(
            Place(cell.Item1, cell.Item2),
            Light(swatch[cell.Item1 * columns + cell.Item2]) * (float)((1d - most / cell.Item3) * _covered[cell.Item1, cell.Item2]))).Strict();
        Matrix<double> kept = level.Map(at => at > most ? most / at : 1d, Zeros.Include);
        _light = Seq(0, 1, 2).Map(lane => Cells(cell => Light(cell)[lane]).PointwiseMultiply(kept)).Strict();
        _weight = _covered.PointwiseDivide((level.PointwiseMinimum(most) + double.Max(most / contrast, double.Exp2(-30))).PointwisePower(2d));
        double whole = _weight.RowSums().Sum();
        double broadest = 1d / Vector2.DistanceSquared(-Vector2.One, Vector2.One);
        double finest = double.Pow(swatch.Size.ShortSide / 4d, 2d);
        _scales = toSeq(Enumerable.Sequence(0, int.Max(0, (int)double.Floor(2d * double.Log2(finest / broadest))), 1)).Map(step => {
            double sharpness = broadest * double.Exp2(0.5d * step);
            (Matrix<double> down, Matrix<double> across) = (Falling(_down, sharpness), Falling(_across, sharpness));
            Matrix<double> power = Seen(down.PointwisePower(2d), _weight, across.PointwisePower(2d)) - Seen(down, _weight, across).PointwisePower(2d) / whole;
            return new Scale(sharpness, down, across, power.PointwiseMaximum(1e-6d * whole));
        }).Strict();

        Matrix<double> Cells(Func<Vector4, double> read) => Matrix<double>.Build.Dense(rows, columns, (row, column) => read(swatch[row * columns + column]));

        static Vector3 Light(Vector4 cell) => Vector3.MinNumber(Vector3.MaxNumber(cell.AsVector3(), Vector3.Zero), new Vector3((float)Half.MaxValue));

        static Matrix<double> Falling(double[] places, double sharpness)
            => Matrix<double>.Build.Dense(places.Length, places.Length, (at, center) => double.Exp(-sharpness * (places[at] - places[center]) * (places[at] - places[center])));
    }

    internal (Vector3 Even, Seq<(Vector2 Center, float Sharpness, Vector3 Light)> Lamps) Lights(int lamps, float radius, double minimumShare) {
        Seq<Glare> brightest = toSeq(_glare.OrderByDescending(static cell => cell.Level));
        Seq<(Vector2 Center, float Sharpness, Vector3 Light)> suns = toSeq(LanguageExt.List.unfold(brightest, remaining =>
                remaining.Head.Map(peak => remaining.Partition(cell => Vector2.Distance(cell.At, peak.At) < radius))))
            .Map(static near => (Cells: near, Level: near.Sum(static cell => cell.Level)))
            .Filter(group => group.Level > minimumShare * _lit).Take(lamps).Map(group => Sun(group.Cells, group.Level)).Strict();
        Fitted even = Solved([]);
        Fitted found = Lit(even, lamps - suns.Count, minimumShare * even.Error);
        return (Fit(0), (suns + toSeq(found.Glows.AsEnumerable().Index()).Map(row =>
            (Center: Place(row.Item.Row, row.Item.Column), Sharpness: (float)_scales[row.Item.Scale].Sharpness, Light: Fit(row.Index + 1)))).Strict());

        Vector3 Fit(int at) => new((float)found.Shares[0][at], (float)found.Shares[1][at], (float)found.Shares[2][at]);
    }

    private Vector2 Place(int row, int column) => new((float)_across[column], (float)_down[row]);

    private (Vector2 Center, float Sharpness, Vector3 Light) Sun(Seq<Glare> near, float level) {
        Vector2 center = near.Fold(Vector2.Zero, static (sum, cell) => sum + cell.Level * cell.At) / level;
        float spread = near.Sum(cell => cell.Level * Vector2.DistanceSquared(cell.At, center)) / level;
        float sharpness = 1f / float.Max(spread, 1f / (float)_scales[_scales.Count - 1].Sharpness);
        double glow = Dot(_covered, Matrix<double>.Build.Dense(_down.Length, _across.Length,
            (row, column) => double.Exp(-sharpness * Vector2.DistanceSquared(Place(row, column), center))));
        return (center, sharpness, near.Fold(Vector3.Zero, static (sum, cell) => sum + cell.Light) / (float)glow);
    }

    // --- [LAMPS]

    private Fitted Lit(Fitted held, int lamps, double trace) {
        Fitted next = lamps > 0 && held.Error > trace ? Settled(Solved(held.Glows.Add(Brightest(held))), trace) : held;
        return held.Error - next.Error > trace ? Lit(next, lamps - 1, trace) : held;
    }

    private Fitted Settled(Fitted held, double trace) {
        Fitted next = toSeq(Range(0, held.Glows.Count)).Fold(held, (fit, lamp) => Solved(fit.Glows.SetItem(lamp, Brightest(Solved(fit.Glows.RemoveAt(lamp))))));
        return held.Error - next.Error > trace ? Settled(next, trace) : next.Error < held.Error ? next : held;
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
        Seq<Matrix<double>> shapes = Matrix<double>.Build.Dense(_down.Length, _across.Length, 1d)
            .Cons(toSeq(glows).Map(glow => _scales[glow.Scale].Down.Column(glow.Row).OuterProduct(_scales[glow.Scale].Across.Column(glow.Column)))).Strict();
        Seq<Matrix<double>> weighted = shapes.Map(shape => shape.PointwiseMultiply(_weight)).Strict();
        Matrix<double> shared = Matrix<double>.Build.Dense(shapes.Count, shapes.Count, (row, column) => Dot(weighted[row], shapes[column]));
        Matrix<double> steadied = shared + Matrix<double>.Build.DiagonalIdentity(shapes.Count) * (1e-9d * shared[0, 0]);
        Arr<int> active = [.. Enumerable.Range(0, shapes.Count)];
        Seq<double[]> shares = _light.Map(plane => Shared(steadied, [.. weighted.Map(shape => Dot(shape, plane))], active)).Strict();
        Seq<Matrix<double>> left = _light.Zip(shares).Map(row => toSeq(shapes.AsEnumerable().Index()).Fold(row.First, (plane, shape) => plane - shape.Item * row.Second[shape.Index])).Strict();
        return new(glows, shares, left, left.Sum(plane => Dot(plane.PointwiseMultiply(_weight), plane)));
    }

    private static double[] Shared(Matrix<double> shared, double[] seen, Arr<int> kept) {
        Matrix<double> active = kept.Count == seen.Length ? shared : Matrix<double>.Build.Dense(kept.Count, kept.Count, (row, column) => shared[kept[row], kept[column]]);
        DenseVector observations = kept.Count == seen.Length ? new DenseVector(seen) : DenseVector.Create(kept.Count, row => seen[kept[row]]);
        MathNet.Numerics.LinearAlgebra.Vector<double> solved = active.Cholesky().Solve(observations);
        int least = solved.MinimumIndex();
        return solved[least] switch {
            < 0d when kept.Count > 1 => Shared(shared, seen, kept.RemoveAt(least)),
            < 0d => new double[seen.Length],
            _ when kept.Count == seen.Length => [.. solved],
            _ => DenseVector.OfIndexedEnumerable(seen.Length, kept.AsEnumerable().Zip(solved)).Values,
        };
    }

    private static Matrix<double> Seen(Matrix<double> down, Matrix<double> plane, Matrix<double> across) => down.TransposeThisAndMultiply(plane).Multiply(across);

    private static double Dot(Matrix<double> first, Matrix<double> second) => first.PointwiseMultiply(second).RowSums().Sum();
}
