using System.Numerics;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics;
using MathNet.Numerics.Random;
using MathNet.Numerics.Statistics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Linemerge;
using NetTopologySuite.Operation.Polygonize;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Histogram {
    public Scale Scale { get; }
    public Seq<(float Low, float High, double Weight, int Count)> Bins { get; }
    public (double Weight, int Count) Underflow { get; }
    public (double Weight, int Count) Overflow { get; }
    public (double Weight, int Count) Invalid { get; }

    private Histogram(Scale scale, Seq<float> edges, (double Weight, int Count)[] totals)
        => (Scale, Bins, Underflow, Overflow, Invalid) = (
            scale,
            edges.Zip(edges.Tail).Map((bin, index) => (bin.First, bin.Second, totals[index + 1].Weight, totals[index + 1].Count)).Strict(),
            totals[0], totals[^2], totals[^1]);

    public int InRangeCount => Bins.Sum(static bin => bin.Count);
    public double InRangeWeight => Bins.Sum(static bin => bin.Weight);
    public int TotalCount => InRangeCount + Underflow.Count + Overflow.Count + Invalid.Count;

    // --- [BINNING]

    public static Fin<Histogram> Of(Samples values, Option<Scale> scale = default, Option<Seq<float>> edges = default, Option<Samples> weights = default) {
        Scale held = scale.IfNone(Scale.Free);
        return from _ in Fault.Unless(weights.ForAll(mass => mass.Items.Length == values.Items.Length), ChartReason.Uneven, values.Items.Length)
               from cuts in edges.Match(Some: static stated => stated.Map(static edge => edge + 0f).Strict(), None: () => Cut(values, held))
               from ordered in Fault.Unless(cuts.Count > 1 && cuts.ForAll(float.IsFinite) && cuts.Zip(cuts.Tail).ForAll(static bin => bin.First < bin.Second), ChartReason.Order, cuts)
               select new Histogram(held, cuts, Counted(values, weights, [.. cuts], held.Curve));
    }

    private static Fin<Seq<float>> Cut(Samples values, Scale scale) {
        double start = scale.Curve.Warped(scale.Origin) is var warped && double.IsFinite(warped) ? warped : 0d;
        float[] places = [.. values.Items.Select(value => (float)(scale.Curve.Warped(value) - start)).Where(float.IsFinite)];
        return Fault.Unless(places.Length > 0, ChartReason.Empty, values.Items.Length)
            .Map(_ => DataExtent.Of(places).Breaks(1f / (float)(Math.Log2(places.Length) + 1d)).Map(place => (float)scale.Curve.Unwarped(place + start) + 0f).Strict());
    }

    private static (double Weight, int Count)[] Counted(Samples values, Option<Samples> weights, float[] edges, ScaleCurve curve) {
        ReadOnlySpan<float> items = values.Items.AsSpan();
        ReadOnlySpan<float> mass = weights.Map(static held => held.Items).IfNone([]).AsSpan();
        (double Weight, int Count)[] totals = new (double Weight, int Count)[edges.Length + 2];
        for (int index = 0; index < items.Length; index++) {
            float item = items[index];
            float weight = mass.IsEmpty ? 1f : mass[index];
            bool weighs = weight is >= 0f and < float.PositiveInfinity;
            int slot = weighs && double.IsFinite(curve.Warped(item))
                ? edges.AsSpan().BinarySearch(item) switch { < 0 and var next => ~next, var exact => int.Max(1, exact) }
                : edges.Length + 1;
            totals[slot] = (totals[slot].Weight + (weighs ? weight : 0d), totals[slot].Count + 1);
        }

        return totals;
    }

    // --- [DRAWING]

    public Figure Figure {
        get {
            double width = (double)Bins[0].High - Bins[0].Low;
            double start = Bins[0].Low + width / 2d;
            return Some(Bins).Filter(bins => bins.ForAll(bin => Precision.AlmostEqualRelative((double)bin.High - bin.Low, width)))
                .Bind(bins => AxisRange.Validated((float)start, (float)(start + width * int.Max(1, bins.Count - 1))).ToOption())
                .Map<Figure>(centers => new Figure.Bars(centers, Samples.Immutable([.. Bins.Map(static bin => (float)bin.Weight)])))
                .IfNone(() => new Figure.Path([
                    new(Bins[0].Low, 0f),
                    .. Bins.Bind(static bin => Seq(new Vector2(bin.Low, (float)bin.Weight), new Vector2(bin.High, (float)bin.Weight))),
                    new(Bins[^1].High, 0f),
                ]) { Closed = true });
        }
    }
}

file sealed class Isolines(PlotFrame frame, Figure.Field field, bool lines, float least) {
    private const int Corners = 4;

    private static readonly (int From, int To)[][] s_parted = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, Corners - 1))];
    private static readonly (int From, int To)[][] s_joined = [.. Enumerable.Range(0, 1 << Corners).Select(static shape => Cuts(shape, 1))];

    private readonly int _width = field.Columns + 2;
    private readonly float[] _heights = Padded(field, lines);

    private static (int From, int To)[] Cuts(int shape, int turn)
        => [.. from leaving in Enumerable.Range(0, Corners)
               where Corner(shape, leaving) && !Corner(shape, leaving + 1)
               select (leaving, Enumerable.Range(1, Corners - 1).Select(step => (leaving + turn * step) % Corners).First(edge => !Corner(shape, edge) && Corner(shape, edge + 1)))];

    private static bool Corner(int shape, int corner) => ((shape >> (corner % Corners)) & 1) is 1;

    private static float[] Padded(Figure.Field field, bool lines) {
        float[] heights = new float[(field.Columns + 2) * (field.Rows + 2)];
        System.Array.Fill(heights, float.NegativeInfinity);
        Span2D<float> padded = new(heights, field.Rows + 2, field.Columns + 2);
        field.Values.Values.Span.AsSpan2D(field.Rows, field.Columns).CopyTo(padded[1..^1, 1..^1]);
        if (!lines) return heights;

        padded.GetRowSpan(1).CopyTo(padded.GetRowSpan(0));
        padded.GetRowSpan(field.Rows).CopyTo(padded.GetRowSpan(field.Rows + 1));
        for (int row = 0; row < padded.Height; row++) (padded[row, 0], padded[row, field.Columns + 1]) = (padded[row, 1], padded[row, field.Columns]);
        return heights;
    }

    internal Seq<(Figure.Path Path, Tick Level)> At(Tick level)
        => Some(level.Value).Filter(float.IsFinite).Map(at => (lines ? Merged(Segments(at)) : Enclosed(Segments(at)))
            .Map(path => path with { Vertices = Placed(path.Vertices), Holes = path.Holes.Map(Placed).Filter(Reaches).Strict() })
            .Filter(path => !path.Closed || Reaches(path.Vertices)).Map(path => (path, level)).Strict()).IfNone([]);

    private static Seq<Figure.Path> Enclosed(LineString[] segments) {
        Polygonizer polygons = new(extractOnlyPolygonal: true);
        polygons.Add(segments);
        return toSeq(polygons.GetPolygons().OrderBy(static polygon => polygon.Area)).Bind(static polygon => Figure.Path.Of(polygon));
    }

    private static Seq<Figure.Path> Merged(LineString[] segments) {
        LineMerger merger = new();
        merger.Add(segments);
        return toSeq(merger.GetMergedLineStrings()).Bind(static line => Figure.Path.Of(line));
    }

    private LineString[] Segments(float threshold)
        => [.. from row in Enumerable.Range(0, field.Rows + 1)
               from column in Enumerable.Range(0, field.Columns + 1)
               let node = row * _width + column
               let shape = Inside(node, threshold) | (Inside(node + 1, threshold) << 1)
                   | (Inside(node + _width + 1, threshold) << 2) | (Inside(node + _width, threshold) << 3)
               where shape is > 0 and < 15 && (!lines || (float.IsFinite(_heights[node]) && float.IsFinite(_heights[node + 1])
                   && float.IsFinite(_heights[node + _width]) && float.IsFinite(_heights[node + _width + 1])))
               from cut in Cut(node, shape, threshold)
               let start = Crossed(node, cut.From, threshold)
               let end = Crossed(node, cut.To, threshold)
               where start != end
               select GeometryFactory.Default.CreateLineString([new(start.X, start.Y), new(end.X, end.Y)])];

    private int Inside(int node, float threshold) => float.IsFinite(_heights[node]) && _heights[node] >= threshold ? 1 : 0;

    private (int From, int To)[] Cut(int node, int shape, double threshold) {
        return (shape is 5 or 10 && Joins() ? s_joined : s_parted)[shape];

        bool Joins() {
            double primary = (_heights[node] - threshold) * (_heights[node + _width + 1] - threshold);
            double secondary = (_heights[node + 1] - threshold) * (_heights[node + _width] - threshold);
            return double.IsFinite(primary) && double.IsFinite(secondary) && (shape is 5 ? primary >= secondary : secondary >= primary);
        }
    }

    private SKPoint Crossed(int node, int edge, float threshold) {
        int offset = edge switch { 1 => 1, 2 => _width, _ => 0 };
        int low = node + offset;
        int high = low + (int.IsEvenInteger(edge) ? 1 : _width);
        (double left, double right) = (_heights[low], _heights[high]);
        float share = double.IsFinite(left) && double.IsFinite(right) ? (float)((threshold - left) / (right - left)) : 0.5f;
        return Vector2.Lerp(Center(low), Center(high), share);
    }

    private Vector2 Center(int node) {
        Vector2 center = new((node % _width - 0.5f) / field.Columns, (node / _width - 0.5f) / field.Rows);
        return lines ? Vector2.Clamp(center, Vector2.Zero, Vector2.One) : center;
    }

    private Seq<Vector2> Placed(Seq<Vector2> line) => frame.Plane.Valued([.. line]);

    private bool Reaches(Seq<Vector2> loop) {
        if (!(least > 0f)) return true;
        SKPoint[] placed = frame.Placed(loop);
        return float.Max(placed.Max(static at => at.X) - placed.Min(static at => at.X), placed.Max(static at => at.Y) - placed.Min(static at => at.Y)) >= least;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Distributions {
    private const double Tail = 3d;
    private static readonly double s_gaussianSupport = double.Sqrt(-2d * double.Log(double.BitIncrement(1d) - 1d));
    private static readonly Vector2 s_half = new(0.5f);

    // --- [KERNELS]

    internal static Fin<Figure> Estimated(double[] ordered, Option<Factor> bandwidth, Option<AxisRange> domain, int count, Option<Func<double, double>> kernel)
        => from _ in (Fault.Unless(count > 1, ChartReason.Range, count), Fault.Unless(ordered.Length > 0, ChartReason.Empty, ordered.Length)).Apply(static (_, _) => unit).As()
           from smoothing in bandwidth.Match(Some: static held => held, None: () => Silverman(ordered))
           let width = (double)(float)smoothing
           from across in domain.Match(Some: static held => held, None: () => AxisRange.Validated((float)(ordered[0] - Tail * width), (float)(ordered[^1] + Tail * width)))
           let estimate = kernel.Match<Func<double, float>>(
               Some: weigh => at => (float)KernelDensity.Estimate(at, width, ordered, weigh),
               None: () => at => (float)Gaussian(ordered, at, width))
           select (Figure)new Figure.Curve(across, new Samples(Generate.LinearSpacedMap(count, across.From, across.To, estimate))) {
               Fill = Some<Floor>(0f),
               Interpolation = Interpolation.Monotone,
           };

    private static Fin<Factor> Silverman(double[] ordered) {
        double deviation = ArrayStatistics.StandardDeviation(ordered);
        double robust = double.MinNumber(deviation, SortedArrayStatistics.InterquartileRange(ordered) / 1.34d);
        double spread = Seq(robust, deviation, Math.Abs(ordered[0])).Find(static held => held > 0d).IfNone(1d);
        return Factor.Validated((float)(0.9d * spread * Math.Pow(ordered.Length, -0.2d)));
    }

    private static double Gaussian(double[] ordered, double at, double bandwidth) {
        ReadOnlySpan<double> held = ordered;
        double reach = s_gaussianSupport * bandwidth;
        int start = held.UpperBound(double.BitDecrement(at - reach));
        int length = held.UpperBound(at + reach) - start;
        return length switch {
            0 => 0d,
            _ => KernelDensity.EstimateGaussian(at, bandwidth, new ArraySegment<double>(ordered, start, length)) * length / ordered.Length,
        };
    }

    // --- [CONTOURS]

    internal static Seq<Observation> Contours(PlotFrame frame, Figure.Field field, Seq<Tick> levels, bool lines, float least)
        => levels.Bind(new Isolines(frame, field, lines, least).At).Map((held, index) => new Observation(new Key.Ordinal((uint)index), held.Path) {
            At = held.Path.Vertices[0],
            Value = (double)held.Level.Value,
            Role = lines ? Some(held.Level.Major ? StyleRole.IndexContour : StyleRole.Contour) : None,
        }).Strict();

    // --- [BINS]

    internal static Seq<Observation> Hexbins(PlotFrame frame, Seq<Vector2> points, Factor radius) {
        Vector2 origin = frame.Box.Location;
        Vector2 pitch = new Vector2(MathF.Sqrt(3f), 3f) * (float)radius;
        Seq<Vector2> corners = toSeq(Enumerable.Range(0, 6).Select(corner => Vector2.Transform(new Vector2((float)radius, 0f), Matrix3x2.CreateRotation((corner + 0.5f) * MathF.Tau / 6f)))).Strict();
        return toSeq(frame.Placed(points).Select(static (at, index) => (At: (Vector2)at, Index: index)).Where(static held => Figure.Placeable(held.At))
            .GroupBy(held => Binned(held.At - origin, pitch), static held => held.Index))
            .Map(bin => (Bin: bin.Key, Sources: toSeq(bin).Strict(), Middle: origin + bin.Key * pitch))
            .Choose(held => Observation.Outlined(
                frame,
                new Key.Path([
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(MathF.Floor(held.Bin.X)))),
                    new Key.Ordinal(unchecked((uint)int.CreateSaturating(2f * held.Bin.Y))),
                ]),
                held.Sources.Count,
                (SKPoint)held.Middle,
                new Figure.Path(corners.Map(corner => held.Middle + corner)) { Closed = true }).Map(cell => cell with { Sources = held.Sources }))
            .Strict();
    }

    private static Vector2 Binned(Vector2 at, Vector2 pitch)
        => (Even: Vector2.Round(at / pitch), Odd: Vector2.Round(at / pitch - s_half) + s_half) switch {
            (var even, var odd) when Vector2.DistanceSquared(at, even * pitch) <= Vector2.DistanceSquared(at, odd * pitch) => even,
            (_, var odd) => odd,
        };

    // --- [POINTS]

    internal static Figure Dodged(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor radius) {
        double reach = 2d * (float)radius;
        float[] placed = Positions(frame, along, values);
        return Spread(frame, along, placed, [.. SuperEnumerable.Scan(
                Enumerable.Range(0, placed.Length).OrderBy(index => placed[index]),
                (Near: Seq<(float At, float Offset)>(), Index: 0, Offset: 0f),
                (held, index) => {
                    float at = placed[index];
                    Seq<(float At, float Offset)> near = held.Near.Filter(other => other.At > at - reach).Strict();
                    float offset = Cleared(from other in near
                                           let apart = (double)at - other.At
                                           let clear = Math.Sqrt((reach - apart) * (reach + apart))
                                           select (Low: other.Offset - clear, High: other.Offset + clear));
                    return (float.IsFinite(at) ? near.Add((at, offset)) : near, index, offset);
                })
            .Skip(1)
            .OrderBy(static held => held.Index)
            .Select(static held => held.Offset)]);
    }

    internal static Figure Jittered(PlotFrame frame, PhysicalAxis along, Seq<float> values, Factor width, int seed)
        => Spread(frame, along, Positions(frame, along, values),
            System.Array.ConvertAll(Xoshiro256StarStar.Doubles(values.Count, seed), uniform => ((float)uniform - 0.5f) * (float)width));

    private static float Cleared(Seq<(double Low, double High)> taken)
        => toSeq(taken.OrderBy(static span => span.Low))
            .Fold((Active: Option<(double Low, double High)>.None, Blocked: Option<double>.None), static (state, span) => {
                (double low, double high) = state.Active.Match(
                    Some: current => span.Low < current.High ? (current.Low, double.Max(current.High, span.High)) : span,
                    None: () => span);
                return (Some((low, high)), low < 0d && high > 0d ? Some(-double.MinMagnitude(-high, -low)) : state.Blocked);
            }).Blocked.Map(static edge => (float)edge is var at && Math.Abs(at) < Math.Abs(edge)
                ? float.CopySign(float.BitIncrement(float.Abs(at)), at) : at).IfNone(0f);

    private static Figure.Points Spread(PlotFrame frame, PhysicalAxis along, float[] placed, float[] offsets) {
        float middle = along.Cross.Of(new Vector2(frame.Box.MidX, frame.Box.MidY));
        return new Figure.Points(frame.Valued([.. placed.Zip(offsets, (at, offset) => (SKPoint)along.With(along.Cross.With(Vector2.Zero, middle + offset), at))]).IfNone([]));
    }

    private static float[] Positions(PlotFrame frame, PhysicalAxis along, Seq<float> values) {
        PhysicalAxis cross = along.Cross;
        Vector2 middle = cross.With(Vector2.Zero, frame.Plane.Value(cross, (float)Fraction.Half));
        return System.Array.ConvertAll(frame.Placed(values.Map(value => along.With(middle, value))), at => along.Of(at));
    }
}
