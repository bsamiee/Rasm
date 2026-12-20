using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

public enum PathSpace { Data, Screen }

[SmartEnum]
public sealed partial class Interpolation {
    public static readonly Interpolation Linear = new();
    public static readonly Interpolation Monotone = new() { Spline = Some(CubicSpline.InterpolatePchipSorted) };
    public static readonly Interpolation Natural = new() { Spline = Some(CubicSpline.InterpolateNaturalSorted) };
    public static readonly Interpolation BumpX = new() { Bump = Some(PhysicalAxis.Horizontal) };
    public static readonly Interpolation BumpY = new() { Bump = Some(PhysicalAxis.Vertical) };

    [IgnoreMember]
    private Option<Func<double[], double[], CubicSpline>> Spline { get; init; }

    [IgnoreMember]
    private Option<PhysicalAxis> Bump { get; init; }

    internal void Edges(SKPathBuilder path, SKPoint[] knots, Func<SKPoint[], double[]> at, float density, bool closed)
        => (Spline.Filter(_ => knots.Length >= 3).Bind(spline => Fitted(knots, at, spline, closed))
            || Bump.Filter(_ => knots.Length >= 2).Map(along => Bumped(knots, along))).Match(
            Some: controls => {
                path.MoveTo(knots[0]);
                controls.ForEach((held, index) => path.CubicTo(held.First, held.Second, knots[(index + 1) % knots.Length]));
                if (closed) path.Close();
            },
            None: () => path.AddPoly(knots.Length < 3 ? knots : Thinned(knots, 2f * density), closed));

    internal static double[] Chords(SKPoint[] knots)
        => [.. knots.Select((knot, index) => index is 0 ? 0d : SKPoint.Distance(knots[index - 1], knot))
            .Scan(static (length, step) => length + step)];

    private static Option<(Vector2 First, Vector2 Second)[]> Fitted(SKPoint[] knots, Func<SKPoint[], double[]> at, Func<double[], double[], CubicSpline> spline, bool closed) {
        int overlap = closed ? int.Min(knots.Length, 8) : 0;
        SKPoint[] wound = [.. knots[^overlap..], .. knots, .. knots[..overlap]];
        return Some(at(wound)).Filter(static along => Enumerable.Range(1, along.Length - 1).All(index => along[index - 1] < along[index]))
            .Map<(Vector2 First, Vector2 Second)[]>(along => {
                CubicSpline across = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.X));
                CubicSpline up = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.Y));
                Vector2[] tangents = System.Array.ConvertAll(along, held => new Vector2((float)across.Differentiate(held), (float)up.Differentiate(held)));
                return [.. Enumerable.Range(overlap + 1, knots.Length - (closed ? 0 : 1)).Select(index => {
                    float third = (float)((along[index] - along[index - 1]) / 3d);
                    return ((Vector2)wound[index - 1] + tangents[index - 1] * third, (Vector2)wound[index] - tangents[index] * third);
                })];
            });
    }

    private static (Vector2 First, Vector2 Second)[] Bumped(SKPoint[] knots, PhysicalAxis along)
        => [.. Enumerable.Range(1, knots.Length - 1).Select(index => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index - 1], (Vector2)knots[index]);
            float middle = (along.Of(from) + along.Of(to)) / 2f;
            return (along.With(from, middle), along.With(to, middle));
        })];

    private static SKPoint[] Thinned(SKPoint[] knots, float cells) {
        Vector2[] cell = System.Array.ConvertAll(knots, at => Vector2.Round((Vector2)at * cells));
        int settled = System.Array.FindLastIndex(cell, held => held != cell[^1]);
        return [.. knots.Where((_, index) => index is 0 || index == knots.Length - 1 || (index <= settled && cell[index] != cell[index - 1]))];
    }
}

public closed partial record Figure {
    private static Seq<Vector2[]> Unbroken(Vector2[] fractions) => Samples.Runs(System.Array.ConvertAll(fractions, Placeable), 0, fractions.Length).Map(run => fractions[run.Start..run.End]);

    private static float Turned(SKPoint from, SKPoint to) => float.RadiansToDegrees(MathF.Atan2(to.Y - from.Y, to.X - from.X));

    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public PathSpace Space { get; init; }
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        public override Seq<(int Index, Vector2 Value)> Data => Vertices.Map(static (at, index) => (Index: index, Value: at));

        internal override Seq<Marker> Art => Start.ToSeq() + End.ToSeq();

        internal override Reach Reached(PhysicalAxis along) => Reach.Of([.. Vertices.Map(along.Of)]);

        public override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along = default)
            => ClosestDisplayed(Vertices, frame, local, along).Map(held => (held.Index, Value: Vertices[held.Index]));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                Vector2[] placed = frame.Plane.Wrapped(loop);
                SKPoint[] Segment(Vector2 from, Vector2 to) {
                    (SKPoint start, SKPoint end) = pen.Snapped(frame.Projected(from), frame.Projected(to));
                    return [start, end];
                }

                Seq<Vector2[]> lines = closed
                    ? System.Array.FindAll(placed, Placeable) switch {
                        [] => [],
                        [var first, _, .., var last] ring when first == last => [ring[..^1]],
                        var ring => [ring],
                    }
                    : Unbroken(placed);
                lines.Iter(line =>
                    Interpolation.Edges(path, (Interpolation == Interpolation.Linear && Space is PathSpace.Data, line) switch {
                        (true, [var from, var to]) when !closed && frame.Plane.Separable => Segment(from, to),
                        (true, _) => frame.Walked(line, closed, pen),
                        _ => [.. frame.Projected(line).DistinctUntilChanged()],
                    }, Interpolation.Chords, pen.Density, closed));
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Ribbon(frame).Match(
                Some: ribbon => {
                    path.FillType = SKPathFillType.EvenOdd;
                    ribbon.Iter(ring => path.AddPoly(MemoryMarshal.Cast<Vector2, SKPoint>(ring.AsSpan()), close: true));
                },
                None: () => Some(this).Filter(static held => held.Closed).Iter(held => held.Edges(path, frame, pen)));

        internal override Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge)
            => Closed || edge.PointCount < 2
                ? []
                : Start.Map(marker => (Marker: marker, At: edge.GetPoint(0), Degrees: Turned(edge.GetPoint(1), edge.GetPoint(0)))).ToSeq()
                    + End.Map(marker => (Marker: marker, At: edge.LastPoint, Degrees: Turned(edge.GetPoint(edge.PointCount - 2), edge.LastPoint))).ToSeq();

        private Option<Seq<Seq<Vector2>>> Ribbon(PlotFrame frame)
            => from widths in Widths
               where widths.Values.Length == Vertices.Count
               let spine = toSeq(frame.Placed(Vertices).Zip(MemoryMarshal.ToEnumerable(widths.Values)))
                   .Filter(static held => Placeable(held.First) && float.IsFinite(held.Second)).Strict()
               where spine.Count >= 2
               select VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString([.. spine.Map(static held => held.First.Coordinate)]),
                       [.. spine.Map(static held => held.Second / 2d)])
                   .Paths.Bind(static ring => ring.Vertices.Cons(ring.Holes));
    }

    public sealed record Curve(AxisRange Domain, Samples Samples) : Figure {
        public Curve(Samples samples) : this(samples.Indexed, samples) { }

        public Option<Fraction> Step { get; init; }
        public Option<Floor> Fill { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Samples);

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static curve => curve.Samples.Spanned(curve.Domain, 0d),
                vertical: static curve => curve.Fill.Map(static floor => floor.Reach).IfNone(Reach.Empty).Joined(curve.Samples.Reach));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Trace(path, frame, pen, None);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Fill.Iter(floor => Trace(path, frame, pen, floor));

        private void Trace(SKPathBuilder path, PlotFrame frame, Pen pen, Option<Floor> fill) {
            PlotPlane plane = frame.Plane;
            Option<Axis> vertical = plane.Dimension(PhysicalAxis.Vertical);
            Samples upper = Samples.On(vertical);
            (int first, int last) = upper.Visible(plane, Domain);
            float columns = float.Max(1f, frame.Pixels(PhysicalAxis.Horizontal, pen.Device));
            Interpolation shape = Step.IsNone && last - first <= columns ? Interpolation : Interpolation.Linear;
            Seq<(int Start, int End)> runs = upper.Runs((first, last));
            Option<Samples> lower = fill.Bind(floor => floor is Floor.Lower paired ? Some(paired.Samples.On(vertical)) : None);
            Seq<(int Start, int End)> shared = lower.Fold(runs, static (held, samples) => held.Bind(samples.Runs));
            Seq<Vector2[]> tops = Lines(plane, columns, upper, shared);
            fill.Match(
                Some: floor => {
                    (Interpolation interpolation, Seq<Vector2[]> bottoms) = floor switch {
                        Floor.Baseline baseline => (Interpolation.Linear, Levelled(plane, baseline.Value, tops)),
                        Floor.Lower => (shape, lower.Map(samples => Lines(plane, columns, samples, shared)).IfNone([])),
                    };
                    tops.Zip(bottoms).Iter(pair => {
                        Traced(path, frame, pen, shape, pair.First);
                        using SKPath forward = Outline.Built(traced => Traced(traced, frame, pen, interpolation, pair.Second));
                        using SKPath reversed = Outline.Built(traced => traced.ReverseAddPath(forward));
                        path.AddPath(reversed, SKPathAddMode.Extend);
                        path.Close();
                    });
                },
                None: () => tops.Iter(line => Traced(path, frame, pen, shape, line)));
        }

        private static Seq<Vector2[]> Levelled(PlotPlane plane, float value, Seq<Vector2[]> upper)
            => Axis.Bounded(plane.Fraction(PhysicalAxis.Vertical, value)) is var level && float.IsFinite(level)
                ? upper.Map(line => (Vector2[])[line[0] with { Y = level }, line[^1] with { Y = level }]) : [];

        private Seq<Vector2[]> Lines(PlotPlane plane, float columns, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(plane, Domain, columns, runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. line.Window(2, pair => {
                        float jump = float.Lerp(pair[0].X, pair[1].X, (float)step);
                        return (Vector2[])[pair[0], pair[0] with { X = jump }, pair[1] with { X = jump }];
                    }).SelectMany(static stair => stair),
                    line[^1],
                ]).IfNone(line)).Strict();

        private static void Traced(SKPathBuilder path, PlotFrame frame, Pen pen, Interpolation shape, Vector2[] line)
            => shape.Edges(path, shape == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line),
                _ => System.Array.ConvertAll(line, at => Math.Abs((double)at.X - line[0].X)), pen.Density, closed: false);

    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        private static readonly ConditionalWeakTable<Graph, Samples> s_probes = [];

        internal Samples Probed => s_probes.GetValue(this, static graph => new Samples(Generate.LinearSpacedMap(256, 0d, 1d, graph.Probe)));

        internal float Probe(double fraction) => Function((float)double.Lerp(Domain.From, Domain.To, fraction));

        public override Seq<(int Index, Vector2 Value)> Data => Probed.Data(Domain);

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static graph => Reach.Of(graph.Domain.From, graph.Domain.To), vertical: static graph => graph.Probed.Reach);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Axis across = frame.Plane.Ruler(PhysicalAxis.Horizontal);
            float width = pen.Device.MapVector(frame.Matrix.MapVector(1f, 0f)).Length;
            float length = frame.Plane.Separable ? width : float.Max(width, pen.Device.MapVector(frame.Matrix.MapVector(0f, 1f)).Length);
            (from visible in Some((Low: float.Max(Domain.Low, across.Domain.Low), High: float.Min(Domain.High, across.Domain.High)))
             where visible.Low <= visible.High
             let ends = Domain.From < Domain.To ? visible : (Low: visible.High, High: visible.Low)
             let span = (Start: across.Fraction(ends.Low), End: across.Fraction(ends.High))
             let pixels = MathF.Abs(span.End - span.Start) * length * frame.Plane.Length(PhysicalAxis.Horizontal)
             where pixels is >= 0f and < int.MaxValue
             let steps = int.Max(1, (int)MathF.Ceiling(pixels))
             select (Visible: visible, At: Enumerable.Range(0, steps + 1).Select(step => float.Lerp(span.Start, span.End, step / (float)steps)).ToArray())).Iter(held => {
                 TensorPrimitives.Clamp(across.Values(held.At), held.Visible.Low, held.Visible.High, held.At);
                 Unbroken(frame.Plane.Fractions([.. held.At.DistinctUntilChanged().Select(at => new Vector2(at, float.IsFinite(at) ? Function(at) : float.NaN))]))
                     .Iter(line => Interpolation.Linear.Edges(path, frame.Walked(line, closed: false, pen), Interpolation.Chords, pen.Density, closed: false));
             });
        }

        public override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along = default)
            => along.Exists(static axis => axis == PhysicalAxis.Vertical) ? base.Nearest(frame, local, along)
                : from at in frame.At(local)
                  where Domain.Contains(at.X)
                  let value = Function(at.X)
                  where float.IsFinite(value) && float.IsFinite(frame.Plane.Fraction(PhysicalAxis.Vertical, value))
                  select (Index: 0, Value: new Vector2(at.X, value));
    }
}
