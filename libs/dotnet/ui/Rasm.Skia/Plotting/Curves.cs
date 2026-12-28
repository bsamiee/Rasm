using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PathSpace { Data, Screen }

[SmartEnum]
public sealed partial class Interpolation {
    public static readonly Interpolation Linear = new();
    public static readonly Interpolation Monotone = new() { Spline = Some(CubicSpline.InterpolatePchipSorted) };
    public static readonly Interpolation Makima = new() {
        Spline = Some<Func<double[], double[], CubicSpline>>(static (x, y) => x.Length >= 5 ? CubicSpline.InterpolateMakimaSorted(x, y) : CubicSpline.InterpolatePchipSorted(x, y)),
    };
    public static readonly Interpolation Natural = new() { Spline = Some(CubicSpline.InterpolateNaturalSorted) };
    public static readonly Interpolation BumpX = new() { Bump = Some(PhysicalAxis.Horizontal) };
    public static readonly Interpolation BumpY = new() { Bump = Some(PhysicalAxis.Vertical) };

    [IgnoreMember]
    private Option<Func<double[], double[], CubicSpline>> Spline { get; init; }

    [IgnoreMember]
    private Option<PhysicalAxis> Bump { get; init; }

    public SKPath Through(Seq<Vector2> knots, bool closed = false)
        => Outline.Built(path => Edges(path, [.. knots.Map(static knot => (SKPoint)knot)], Chords, closed));

    internal void Edges(SKPathBuilder path, SKPoint[] knots, Func<SKPoint[], double[]> at, bool closed, bool reversed = false) {
        if (knots.Length is 0) return;
        if (!System.Array.TrueForAll(knots, static point => Figure.Placeable(point))) {
            if (!closed && !reversed) Samples.Runs(System.Array.ConvertAll(knots, static point => Figure.Placeable(point)), 0, knots.Length)
                .Iter(run => Edges(path, knots[run.Start..run.End], Chords, closed: false));
            return;
        }

        (Spline.Filter(_ => knots.Length >= 3).Bind(spline => Fitted(knots, at, spline, closed))
            || Bump.Filter(_ => knots.Length >= 2).Map(along => Bumped(knots, along, closed))).Match(
            Some: controls => {
                if (reversed) path.LineTo(knots[^1]);
                else path.MoveTo(knots[0]);
                for (int index = 0; index < controls.Length; index++) {
                    int segment = reversed ? controls.Length - 1 - index : index;
                    (Vector2 first, Vector2 second) = controls[segment];
                    if (reversed) path.CubicTo(second, first, knots[segment]);
                    else path.CubicTo(first, second, knots[(segment + 1) % knots.Length]);
                }

                if (closed) path.Close();
            },
            None: () => {
                if (reversed) for (int index = knots.Length - 1; index >= 0; index--) path.LineTo(knots[index]);
                else path.AddPoly(knots, closed);
            });
    }

    internal static double[] Chords(SKPoint[] knots)
        => [.. SuperEnumerable.Scan(knots.Zip(knots.Skip(1), static (from, to) => double.Hypot((double)to.X - from.X, (double)to.Y - from.Y)),
            0d, static (length, step) => length + step)];

    private static Option<(Vector2 First, Vector2 Second)[]> Fitted(SKPoint[] knots, Func<SKPoint[], double[]> at, Func<double[], double[], CubicSpline> spline, bool closed) {
        int overlap = closed ? 2 : 0;
        SKPoint[] wound = closed ? [.. knots[^overlap..], .. knots, .. knots[..overlap]] : knots;
        return Some(at(wound)).Filter(static along => Enumerable.Range(1, along.Length - 1).All(index => along[index - 1] < along[index]))
            .Map<(Vector2 First, Vector2 Second)[]>(along => {
                CubicSpline across = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.X));
                CubicSpline up = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.Y));
                Vector2[] tangents = [.. along.Skip(overlap).Take(knots.Length).Select(held => new Vector2((float)across.Differentiate(held), (float)up.Differentiate(held)))];
                return [.. Enumerable.Range(0, knots.Length - (closed ? 0 : 1)).Select(index => {
                    int next = (index + 1) % knots.Length;
                    float third = (float)((along[overlap + index + 1] - along[overlap + index]) / 3d);
                    return ((Vector2)knots[index] + tangents[index] * third, (Vector2)knots[next] - tangents[next] * third);
                })];
            });
    }

    private static (Vector2 First, Vector2 Second)[] Bumped(SKPoint[] knots, PhysicalAxis along, bool closed)
        => [.. Enumerable.Range(0, knots.Length - (closed ? 0 : 1)).Select(index => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index], (Vector2)knots[(index + 1) % knots.Length]);
            float middle = float.Lerp(along.Of(from), along.Of(to), 0.5f);
            return (along.With(from, middle), along.With(to, middle));
        })];
}

public closed partial record Figure {
    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public PathSpace Space { get; init; }
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        public override Seq<DataPoint> Data => Vertices.Map(static (at, index) => new DataPoint(index, at));

        internal override Seq<Marker> Art => Start.ToSeq() + End.ToSeq();

        internal override Reach Reached(PhysicalAxis along) => Reach.Of([.. Vertices.Map(along.Of)]);

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => ClosestDisplayed(Vertices, frame, local, along, admitted).Map(index => new DataPoint(index, Vertices[index]));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                Vector2[] placed = Space is PathSpace.Data && frame.Plane is PlotPlane.Polar ? frame.Plane.Fractions([.. loop]) : frame.Plane.Wrapped(loop);
                SKPoint[] Segment(Vector2 from, Vector2 to) {
                    (SKPoint start, SKPoint end) = pen.Snapped(frame.Projected(from), frame.Projected(to));
                    return [start, end];
                }

                Seq<Vector2[]> lines = closed ? placed switch {
                    [var first, _, .., var last] when first == last => [placed[..^1]],
                    _ => [placed],
                } : Unbroken(placed);
                lines.Iter(line =>
                    Interpolation.Edges(path, (Interpolation == Interpolation.Linear && Space is PathSpace.Data, line) switch {
                        (true, [var from, var to]) when !closed && frame.Plane.Separable => Segment(from, to),
                        (true, _) => frame.Walked(line, closed, pen),
                        _ => [.. frame.Projected(line).DistinctUntilChanged()],
                    }, Interpolation.Chords, closed));
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => (from widths in Widths
                where widths.Values.Length == Vertices.Count
                let spine = frame.Placed(Vertices).Zip(MemoryMarshal.ToEnumerable(widths.Values)).ToArray()
                let runs = Samples.Runs(System.Array.ConvertAll(spine, static held => Placeable(held.First) && float.IsFinite(held.Second)), 0, spine.Length)
                select runs.Filter(static run => run.End - run.Start >= 2).Bind(run => {
                    (SKPoint First, float Second)[] section = spine[run.Start..run.End];
                    return VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString(System.Array.ConvertAll(section, static held => new Coordinate(held.First.X, held.First.Y))),
                        System.Array.ConvertAll(section, static held => held.Second / 2d)).Paths.Bind(static ring => ring.Vertices.Cons(ring.Holes));
                })).Match(
                Some: ribbon => {
                    path.FillType = SKPathFillType.EvenOdd;
                    ribbon.Iter(ring => path.AddPoly(MemoryMarshal.Cast<Vector2, SKPoint>(ring.AsSpan()), close: true));
                },
                None: () => Some(this).Filter(static held => held.Closed).Iter(held => held.Edges(path, frame, pen)));

        internal override Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge)
            => Some(edge).Filter(held => !Closed && (Start.IsSome || End.IsSome) && held.PointCount >= 2).Map(held => {
                using SKPathMeasure measure = new(held);
                (Option<(Marker Marker, SKPoint At, float Degrees)> start, Option<(Marker Marker, SKPoint At, float Degrees)> end) = (None, None);
                do {
                    float length = measure.Length;
                    if (length is not > 0f) continue;
                    start = start || Start.Bind(marker => Tip(marker, 0f, -1f));
                    end = End.Bind(marker => Tip(marker, length, 1f)) || end;
                } while (measure.NextContour());

                return start.ToSeq() + end.ToSeq();

                Option<(Marker Marker, SKPoint At, float Degrees)> Tip(Marker marker, float distance, float sign)
                    => measure.GetPositionAndTangent(distance, out SKPoint at, out SKPoint tangent)
                        ? Some((marker, at, float.RadiansToDegrees(MathF.Atan2(sign * tangent.Y, sign * tangent.X)))) : None;
            }).IfNone([]);
    }

    public sealed record Curve(AxisRange Domain, Samples Samples) : Figure {
        public Option<Fraction> Step { get; init; }
        public Option<Floor> Fill { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;

        public Curve(Samples samples) : this(samples.Indexed, samples) { }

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
                        Floor.Baseline baseline => (Interpolation.Linear, Axis.Bounded(plane.Fraction(PhysicalAxis.Vertical, baseline.Value)) is var level && float.IsFinite(level)
                            ? tops.Map(line => (Vector2[])[line[0] with { Y = level }, line[^1] with { Y = level }]) : []),
                        Floor.Lower => (shape, lower.Map(samples => Lines(plane, columns, samples, shared)).IfNone([])),
                    };
                    tops.Zip(bottoms).Iter(pair => {
                        TraceLine(path, frame, pen, shape, pair.First, reversed: false);
                        TraceLine(path, frame, pen, interpolation, pair.Second, reversed: true);
                        path.Close();
                    });
                },
                None: () => tops.Iter(line => TraceLine(path, frame, pen, shape, line, reversed: false)));
        }

        private Seq<Vector2[]> Lines(PlotPlane plane, float columns, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(plane, Domain, columns, runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. line.Window(2, pair => {
                        float jump = float.Lerp(pair[0].X, pair[1].X, (float)step);
                        return (Vector2[])[pair[0], pair[0] with { X = jump }, pair[1] with { X = jump }];
                    }).SelectMany(static stair => stair),
                    line[^1],
                ]).IfNone(line)).Strict();

        private static void TraceLine(SKPathBuilder path, PlotFrame frame, Pen pen, Interpolation shape, Vector2[] line, bool reversed)
            => shape.Edges(path, shape == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line),
                _ => System.Array.ConvertAll(line, at => Math.Abs((double)at.X - line[0].X)), closed: false, reversed: reversed);
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        private static readonly ConditionalWeakTable<Graph, Samples> s_probes = [];

        internal Samples Probed => s_probes.GetValue(this, static graph => new Samples(Generate.LinearSpacedMap(256, 0d, 1d, graph.Probe)));

        public override Seq<DataPoint> Data => Probed.Data(Domain);

        internal float Probe(double fraction) => Function((float)double.Lerp(Domain.From, Domain.To, fraction));

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static graph => Reach.Of(graph.Domain.From, graph.Domain.To), vertical: static graph => graph.Probed.Reach);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Axis across = frame.Plane.Ruler(PhysicalAxis.Horizontal);
            float horizontal = frame.Pixels(PhysicalAxis.Horizontal, pen.Device);
            float length = frame.Plane.Separable ? horizontal : float.Max(horizontal, frame.Pixels(PhysicalAxis.Vertical, pen.Device));
            (from visible in Some((Low: float.Max(Domain.Low, across.Domain.Low), High: float.Min(Domain.High, across.Domain.High)))
             where visible.Low <= visible.High
             let ends = Domain.From < Domain.To ? visible : (Low: visible.High, High: visible.Low)
             let span = (Start: across.Fraction(ends.Low), End: across.Fraction(ends.High))
             let pixels = MathF.Abs(span.End - span.Start) * length
             where pixels is >= 0f and < int.MaxValue
             let steps = int.Max(1, (int)MathF.Ceiling(pixels))
             select (Visible: visible, At: Enumerable.Range(0, steps + 1).Select(step => float.Lerp(span.Start, span.End, step / (float)steps)).ToArray())).Iter(held => {
                 TensorPrimitives.Clamp(across.Values(held.At), held.Visible.Low, held.Visible.High, held.At);
                 Unbroken(frame.Plane.Fractions([.. held.At.DistinctUntilChanged().Select(at => new Vector2(at, float.IsFinite(at) ? Function(at) : float.NaN))]))
                     .Iter(line => Interpolation.Linear.Edges(path, frame.Walked(line, closed: false, pen), Interpolation.Chords, closed: false));
             });
        }

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => along.Exists(static axis => axis == PhysicalAxis.Vertical) ? base.Closest(frame, local, along, reach, admitted)
                : from at in frame.At(local)
                  where Domain.Contains(at.X)
                  let value = Function(at.X)
                  let datum = new DataPoint(0, new Vector2(at.X, value))
                  where float.IsFinite(value) && admitted(datum.Value)
                  select datum;
    }

    private static Seq<Vector2[]> Unbroken(Vector2[] fractions) => Samples.Runs(System.Array.ConvertAll(fractions, Placeable), 0, fractions.Length).Map(run => fractions[run.Start..run.End]);
}
