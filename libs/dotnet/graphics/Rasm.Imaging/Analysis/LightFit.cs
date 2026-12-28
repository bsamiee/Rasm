using System.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LightFit {
    private readonly record struct Glow(int Scale, int Row, int Column);

    private sealed record Scale(double Sharpness, Matrix<double> Down, Matrix<double> Across, Matrix<double> Power);

    private sealed record Fitted(Arr<Glow> Glows, Seq<Vector<double>> Shares, Seq<Matrix<double>> Left, double Error);

    private readonly record struct Glare(Vector2 At, Vector3 Light) {
        internal float Level => Vector3.Dot(Gamut.StandardRgb.Luminance, Light);
    }

    private const double Outshining = 16d;
    private const float Reach = 0.3f;
    private const int Settling = 16;
    private const double Trace = 0.02d;
    private const int Sweeps = 4;

    private readonly Vector<double> _across;
    private readonly Vector<double> _down;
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
        _across = Vector<double>.Build.Dense(columns, column => (2d * column + 1d) / columns - 1d);
        _down = Vector<double>.Build.Dense(rows, row => 1d - (2d * row + 1d) / rows);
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

        static Matrix<double> Falling(Vector<double> places, double sharpness)
            => Matrix<double>.Build.Dense(places.Count, places.Count, (at, center) => double.Exp(-sharpness * (places[at] - places[center]) * (places[at] - places[center])));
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
        double glow = Dot(_covered, Matrix<double>.Build.Dense(_down.Count, _across.Count,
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
        Seq<Matrix<double>> shapes = (Matrix<double>.Build.Dense(_down.Count, _across.Count, 1d)
            .Cons(toSeq(glows).Map(glow => _scales[glow.Scale].Down.Column(glow.Row).OuterProduct(_scales[glow.Scale].Across.Column(glow.Column))))).Strict();
        Seq<Matrix<double>> weighted = shapes.Map(shape => shape.PointwiseMultiply(_weight)).Strict();
        Matrix<double> shared = Matrix<double>.Build.Dense(shapes.Count, shapes.Count, (row, column) => Dot(weighted[row], shapes[column]));
        Matrix<double> steadied = shared + Matrix<double>.Build.DiagonalIdentity(shapes.Count) * (1e-9d * shared[0, 0]);
        Seq<Vector<double>> shares = _light.Map(plane =>
            Shared(steadied, Vector<double>.Build.Dense(shapes.Count, row => Dot(weighted[row], plane)), toSeq(Range(0, shapes.Count)))).Strict();
        Seq<Matrix<double>> left = _light.Zip(shares).Map(row => toSeq(shapes.AsEnumerable().Index()).Fold(row.Item1, (plane, shape) => plane - shape.Item * row.Item2[shape.Index])).Strict();
        return new(glows, shares, left, left.Sum(plane => Dot(plane.PointwiseMultiply(_weight), plane)));
    }

    private static Vector<double> Shared(Matrix<double> shared, Vector<double> seen, Seq<int> kept) {
        Vector<double> solved = Matrix<double>.Build.Dense(kept.Count, kept.Count, (row, column) => shared[kept[row], kept[column]]).Cholesky()
            .Solve(Vector<double>.Build.Dense(kept.Count, row => seen[kept[row]]));
        int least = solved.MinimumIndex();
        return solved[least] < 0d && kept.Count > 1
            ? Shared(shared, seen, kept.Filter(shape => shape != kept[least]).Strict())
            : Vector<double>.Build.Dense(seen.Count, shape => toSeq(kept.AsEnumerable().Index()).Find(row => row.Item == shape).Map(row => double.Max(solved[row.Index], 0d)).IfNone(0d));
    }

    private static Matrix<double> Seen(Matrix<double> down, Matrix<double> plane, Matrix<double> across) => down.TransposeThisAndMultiply(plane).Multiply(across);

    private static double Dot(Matrix<double> first, Matrix<double> second) => first.PointwiseMultiply(second).RowSums().Sum();
}
