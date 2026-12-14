using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Pen(float Stroke, float Spacing) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    public static Pen Hit { get; } = new(0f, 0f);

    public float Icon { get; init; }
    public SKMatrix Device { get; init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal float Density => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint local) {
        SKPoint device = Device.MapPoint(local);
        return Local(new SKPoint(Grid(device.X, 0f), Grid(device.Y, 0f)), local);
    }

    internal (SKPoint From, SKPoint To) Snapped(SKPoint from, SKPoint to)
        => (Start: Device.MapPoint(from), End: Device.MapPoint(to), Half: MathF.Round(Device.MapRadius(Stroke), MidpointRounding.ToEven) / 2f) switch {
            var held when held.Start.X.CompareTo(held.End.X) is 0 =>
                (Local(held.Start with { X = Grid(held.Start.X, held.Half) }, from), Local(held.End with { X = Grid(held.End.X, held.Half) }, to)),
            var held when held.Start.Y.CompareTo(held.End.Y) is 0 =>
                (Local(held.Start with { Y = Grid(held.Start.Y, held.Half) }, from), Local(held.End with { Y = Grid(held.End.Y, held.Half) }, to)),
            _ => (from, to),
        };

    private static float Grid(float device, float offset) => MathF.Round(device - offset, MidpointRounding.ToEven) + offset;

    private SKPoint Local(SKPoint device, SKPoint local) => _inverse.Map(held => held.MapPoint(device)).IfNone(local);
}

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

    internal void Edges(SKPathBuilder path, SKPoint[] knots, Func<double[]> at, float density, bool closed)
        => (Spline.Filter(_ => knots.Length >= 3).Map(spline => Fitted(knots, at(), spline)) || Bump.Filter(_ => knots.Length >= 2).Map(along => Bumped(knots, along))).Match(
            Some: controls => {
                path.MoveTo(knots[0]);
                controls.ForEach((held, index) => path.CubicTo(held.First, held.Second, knots[index + 1]));
                Some(path).Filter(_ => closed).Iter(static held => held.Close());
            },
            None: () => path.AddPoly(knots.Length < 3 ? knots : Thinned(knots, 2f * density), closed));

    internal static double[] Chords(SKPoint[] knots)
        => [.. Enumerable.Range(0, knots.Length).Select(index => (double)SKPoint.Distance(knots[int.Max(0, index - 1)], knots[index])).Scan(static (length, step) => length + step)];

    private static (Vector2 First, Vector2 Second)[] Fitted(SKPoint[] knots, double[] at, Func<double[], double[], CubicSpline> spline) {
        CubicSpline across = spline(at, System.Array.ConvertAll(knots, static knot => (double)knot.X));
        CubicSpline up = spline(at, System.Array.ConvertAll(knots, static knot => (double)knot.Y));
        Vector2[] tangents = System.Array.ConvertAll(at, held => new Vector2((float)across.Differentiate(held), (float)up.Differentiate(held)));
        return [.. Enumerable.Range(1, knots.Length - 1).Select(index => (float)((at[index] - at[index - 1]) / 3d) switch {
            var third => ((Vector2)knots[index - 1] + (tangents[index - 1] * third), (Vector2)knots[index] - (tangents[index] * third)),
        })];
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

public sealed record Marker(GlyphSource Art, float Size);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Floor : IInterpolated<Floor> {
    internal Option<float> At(int index) => Switch(index, baseline: static (_, baseline) => Some(baseline.Value), lower: static (at, held) => held.Samples.At(at));

    public Option<Floor> Toward(Floor to, float progress)
        => Switch(
            (To: to, Progress: progress),
            baseline: static (held, from) => Optional(held.To as Baseline).Map(Floor (other) => new Baseline(float.Lerp(from.Value, other.Value, held.Progress))),
            lower: static (held, from) => Optional(held.To as Lower).Bind(other => from.Samples.Toward(other.Samples, held.Progress)).Map(static Floor (samples) => new Lower(samples)));

    public sealed record Baseline(float Value) : Floor;

    public sealed record Lower(Samples Samples) : Floor;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Figure : IInterpolated<Figure> {
    public bool Continuous => this is Path or Curve or Graph;

    public virtual Seq<Datum> Data => Sampled.Map(static held => held.Values.Data(held.Domain)).IfNone([]);

    private protected virtual Option<(AxisRange Domain, Samples Values)> Sampled => None;

    public Option<Figure> Toward(Figure to, float progress)
        => Switch(
            (To: to, Progress: progress),
            path: static (held, source)
                => from other in Optional(held.To as Path)
                   where source.Vertices.Count == other.Vertices.Count && source.Holes.Map(static hole => hole.Count) == other.Holes.Map(static hole => hole.Count)
                   select (Figure)(other with {
                       Vertices = Lerped(source.Vertices, other.Vertices, held.Progress),
                       Holes = toSeq(source.Holes.Zip(other.Holes, (one, two) => Lerped(one, two, held.Progress))),
                       Widths = Blended(source.Widths, other.Widths, held.Progress),
                   }),
            region: static (held, source) => Optional(held.To as Region).Map(Figure (other) => other with { First = Blended(source.First, other.First, held.Progress), Second = Blended(source.Second, other.Second, held.Progress) }),
            curve: static (held, source)
                => from other in Optional(held.To as Curve)
                   from domain in source.Domain.Toward(other.Domain, held.Progress)
                   from samples in source.Samples.Toward(other.Samples, held.Progress)
                   select (Figure)(other with { Domain = domain, Samples = samples, Fill = Blended(source.Fill, other.Fill, held.Progress) }),
            graph: static (held, source)
                => from other in Optional(held.To as Graph)
                   from domain in source.Domain.Toward(other.Domain, held.Progress)
                   select (Figure)(other with { Domain = domain, Function = at => float.Lerp(source.Function(at), other.Function(at), held.Progress) }),
            grid: static (held, _) => Optional(held.To as Grid).Map(static Figure (other) => other),
            points: static (held, source)
                => from other in Optional(held.To as Points)
                   where source.At.Count == other.At.Count
                   select (Figure)(other with {
                       At = Lerped(source.At, other.At, held.Progress),
                       Values = Blended(source.Values, other.Values, held.Progress),
                       Sizes = Blended(source.Sizes, other.Sizes, held.Progress),
                       Opacity = Blended(source.Opacity, other.Opacity, held.Progress),
                   }),
            bars: static (held, source)
                => from other in Optional(held.To as Bars)
                   from domain in source.Domain.Toward(other.Domain, held.Progress)
                   from values in source.Values.Toward(other.Values, held.Progress)
                   select (Figure)(other with { Domain = domain, Values = values, Floor = source.Floor.Toward(other.Floor, held.Progress).IfNone(other.Floor) }),
            box: static (held, source)
                => from other in Optional(held.To as Box)
                   from summary in source.Summary.Toward(other.Summary, held.Progress)
                   select (Figure)(other with { At = float.Lerp(source.At, other.At, held.Progress), Summary = summary }),
            field: static (held, source)
                => from other in Optional(held.To as Field)
                   where source.Columns == other.Columns && source.Rows == other.Rows
                   from values in source.Values.Toward(other.Values, held.Progress)
                   select (Figure)new Field(other.Columns, other.Rows, values),
            label: static (held, source)
                => from other in Optional(held.To as Label)
                   from along in source.Along.Toward(other.Along, held.Progress)
                   select (Figure)(other with { Along = along }));

    internal virtual void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual bool Hits(PlotFrame frame, SKPoint local, float reach) {
        using Outline.Traced interior = Outline.Of(path => Interior(path, frame, Pen.Hit));
        return interior.Contains(local) || (reach > 0f && Banded());

        bool Banded() {
            using Outline.Traced edges = Outline.Of(path => Edges(path, frame, Pen.Hit));
            using SKPaint stroke = new() { Style = SKPaintStyle.Stroke, StrokeWidth = 2f * reach, StrokeJoin = SKStrokeJoin.Round, StrokeCap = SKStrokeCap.Round };
            using Outline.Traced band = Outline.Of(path => _ = SKRect.Inflate(edges.Path.Bounds, reach, reach).Contains(local) && stroke.GetFillPath(edges.Path, path));
            return band.Contains(local);
        }
    }

    internal virtual Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
        => Sampled.Match(
            Some: held => frame.At(local).Bind(at => held.Values.Nearest(held.Domain, at.X)),
            None: () => Data.Strict() switch { var data => frame.Closest(data.Map(static datum => datum.Value), local, along).Map(index => data[index]) });

    internal Option<Datum> Stepped(Option<Datum> from, Option<int> by, int sign) {
        int Target(int count) => int.Clamp(from.Bind(held => by.Map(stride => held.Index + (sign * stride))).IfNone(by.IsSome == sign > 0 ? 0 : count - 1), 0, int.Max(0, count - 1));
        return Sampled.Match(Some: held => held.Values.Settled(held.Domain, Target(held.Values.Values.Length), sign), None: () => Data.At(Target(Data.Count)));
    }

    internal int Shown(PlotPlane plane)
        => Sampled.Match(Some: held => held.Values.Shown(plane, held.Domain), None: () => Data.Count(datum => plane.Contains(PhysicalAxis.Horizontal, None, datum.Value.X)));

    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;

    internal virtual Seq<Marker> Art => [];

    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) {
        Vector2[] blended = new Vector2[to.Count];
        TensorPrimitives.Lerp(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan()), progress, MemoryMarshal.Cast<Vector2, float>(blended.AsSpan()));
        return toSeq(blended);
    }

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T> => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Turned(SKPoint from, SKPoint to) => float.RadiansToDegrees(MathF.Atan2(to.Y - from.Y, to.X - from.X));

    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        public override Seq<Datum> Data => Vertices.Map(static (at, index) => new Datum(index, at));

        internal override Seq<Marker> Art => Start.ToSeq() + End.ToSeq();

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                SKPoint[] knots = (Interpolation == Interpolation.Linear, loop) switch {
                    (true, [var from, var to]) when !closed && frame.Plane.Separable => pen.Snapped(frame.Point(from), frame.Point(to)) switch { var (start, end) => [start, end] },
                    (true, _) => frame.Walked(frame.Plane.Wrapped(loop.AsSpan()), closed, pen),
                    _ => [.. frame.Placed(loop).DistinctUntilChanged()],
                };
                Interpolation.Edges(path, knots, () => Interpolation.Chords(knots), pen.Density, closed);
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
            => Widths.Filter(widths => widths.Values.Length == Vertices.Count && Vertices.Count >= 2).Map(widths => {
                double[] distances = new double[widths.Values.Length];
                TensorPrimitives.ConvertTruncating(widths.Values.Span, distances);
                TensorPrimitives.Multiply(distances, 0.5d, distances);
                return VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString(System.Array.ConvertAll(frame.Placed(Vertices), static at => at.Coordinate)), distances).Paths.Bind(static ring => ring.Vertices.Cons(ring.Holes));
            });
    }

    public sealed record Region : Figure {
        public Option<AxisRange> First { get; init; }
        public Option<AxisRange> Second { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, First), frame.Plane.Spans(PhysicalAxis.Vertical, Second));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Contains(local, First, Second);

        public static Option<Region> Spanning(float left, float right, float low, float high)
            => (AxisRange.Validated(left, right), AxisRange.Validated(low, high)).Apply(static (across, up) => new Region { First = Some(across), Second = Some(up) }).As().ToOption();
    }

    public sealed record Curve(AxisRange Domain, Samples Samples) : Figure {
        public Option<Fraction> Step { get; init; }
        public Option<Floor> Fill { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Samples);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Lines(frame, pen, Samples, Samples.Runs(Samples.Visible(frame.Plane, Domain))).Iter(line => Traced(path, frame, pen, Shaping(frame, pen), line));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Fill.Iter(floor => {
                Seq<(int Start, int End)> runs = Samples.Runs(Samples.Visible(frame.Plane, Domain));
                Seq<(int Start, int End)> shared = floor is Floor.Lower paired ? runs.Bind(paired.Samples.Runs) : runs;
                Seq<Vector2[]> upper = Lines(frame, pen, Samples, shared);
                (Interpolation shape, Seq<Vector2[]> under) = floor.Switch(
                    (Curve: this, Frame: frame, Pen: pen, Upper: upper, Shared: shared),
                    baseline: static (held, baseline) => (Interpolation.Linear, held.Frame.Plane.Fraction(PhysicalAxis.Vertical, baseline.Value) switch {
                        var level => held.Upper.Map(line => (Vector2[])[line[0] with { Y = level }, line[^1] with { Y = level }]),
                    }),
                    lower: static (held, bound) => (held.Curve.Shaping(held.Frame, held.Pen), held.Curve.Lines(held.Frame, held.Pen, bound.Samples, held.Shared)));
                upper.Zip(under).Iter(pair => {
                    using Outline.Traced forth = Outline.Of(traced => Traced(traced, frame, pen, shape, pair.Second));
                    using Outline.Traced back = Outline.Of(traced => traced.ReverseAddPath(forth.Path));
                    Traced(path, frame, pen, Shaping(frame, pen), pair.First);
                    path.AddPath(back.Path, SKPathAddMode.Extend);
                    path.Close();
                });
            });

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => base.Hits(Shaping(frame, Pen.Hit) == Interpolation.Linear ? frame.Near(local, reach) : frame, local, reach);

        private Seq<Vector2[]> Lines(PlotFrame frame, Pen pen, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(frame.Plane, Domain, Columns(frame, pen), runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. line.Window(2, pair => float.Lerp(pair[0].X, pair[1].X, (float)step) switch {
                        var jump => (Vector2[])[pair[0], pair[0] with { X = jump }, pair[1] with { X = jump }],
                    }).SelectMany(static stair => stair),
                    line[^1],
                ]).IfNone(line)).Strict();

        private Interpolation Shaping(PlotFrame frame, Pen pen) => Step.IsNone && Samples.Values.Length <= Columns(frame, pen) ? Interpolation : Interpolation.Linear;

        private static void Traced(SKPathBuilder path, PlotFrame frame, Pen pen, Interpolation shape, Vector2[] line)
            => shape.Edges(path, shape == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line), () => System.Array.ConvertAll(line, static at => (double)at.X), pen.Density, closed: false);

        private static float Columns(PlotFrame frame, Pen pen) => frame.Pixels(PhysicalAxis.Horizontal) * pen.Density;
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Axis across = frame.Plane.Dimension(PhysicalAxis.Horizontal).IfNone(PlotPlane.Cartesian.Unit.X);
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
                 Vector2[] points = frame.Plane.Fractions([.. held.At.DistinctUntilChanged().Select(at => new Vector2(at, float.IsFinite(at) ? Function(at) : float.NaN))]);
                 new Samples(System.Array.ConvertAll(points, static at => at.X + at.Y)).Runs((0, points.Length))
                     .Iter(run => Interpolation.Linear.Edges(path, frame.Walked(points[run.Start..run.End], closed: false, pen), static () => [], pen.Density, closed: false));
             });
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => base.Hits(frame.Near(local, reach), local, reach);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.At(local)
               where Domain.Contains(at.X)
               let value = Function(at.X)
               where float.IsFinite(value) && float.IsFinite(frame.Plane.Fraction(PhysicalAxis.Vertical, value))
               select new Datum(0, new Vector2(at.X, value));
    }

    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => System.Array.ForEach(Placed(frame, pen, tick => tick.Major == Major), at => frame.Plane.GridLine(path, frame, pen, Along, at));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => false;

        internal override float Weight(PlotFrame frame, Pen pen)
            => Major ? 1f : float.Clamp((Placed(frame, pen, static _ => true).Window(2, static pair => MathF.Abs(pair[1] - pair[0])).DefaultIfEmpty(0f).Min() * frame.Pixels(Along) / pen.Spacing) - 1f, 0f, 1f);

        private float[] Placed(PlotFrame frame, Pen pen, Func<Tick, bool> shown)
            => frame.Plane.Dimension(Along).Map(axis => axis.Fractions([.. axis.Ticks(Spacing.IfNone(pen.Spacing) / frame.Pixels(Along)).Filter(shown).Map(static tick => tick.Value)]).ToArray()).IfNone([]);
    }

    public sealed record Points(Seq<Vector2> At) : Figure {
        public Option<Samples> Values { get; init; }
        public Option<Samples> Sizes { get; init; }
        public Option<Samples> Opacity { get; init; }
        public Option<Marker> Marker { get; init; }

        public override Seq<Datum> Data => At.Map(static (at, index) => new Datum(index, at));

        internal override Seq<Marker> Art => Marker.ToSeq();

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Interior(path, frame, pen);
            Dots(frame).Filter(static held => held.Size.IsNone).Iter(held => {
                path.MoveTo(held.At);
                path.LineTo(held.At);
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Dots(frame).Iter(held => held.Size.Iter(size => path.AddCircle(held.At.X, held.At.Y, size * pen.Icon / 2f)));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Closest(At, local, None, reach).IsSome;

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame) => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (at, Sizes.Bind(sizes => sizes.At(index))));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Floor Floor { get; init; } = new Floor.Baseline(0f);
        public Fraction Width { get; init; } = Fraction.MaxValue;

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Values);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            PlotPlane plane = frame.Plane;
            (int start, int end) = Values.Visible(plane, Domain);
            Enumerable.Range(start, end - start).ForEach(index => Bar(plane, index).Iter(bar =>
                plane.Enclose(path, frame, pen, plane.Spans(PhysicalAxis.Horizontal, bar.Left, bar.Right), plane.Spans(PhysicalAxis.Vertical, bar.Top, bar.Bottom))));
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => (from at in frame.Valued(local)
                from datum in Values.Nearest(Domain, at.X)
                from bar in Bar(frame.Plane, datum.Index)
                from region in Region.Spanning(bar.Left, bar.Right, bar.Top, bar.Bottom)
                select region).Exists(region => region.Hits(frame, local, reach));

        private Option<SKRect> Bar(PlotPlane plane, int index) {
            float half = (float)Width * plane.Bandwidth * MathF.Abs(Values.Slot(Domain)) / 2f;
            float center = Values.Across(Domain, index);
            return Some(new SKRect(center - half, Floor.At(index).IfNone(float.NaN), center + half, Values.Values.Span[index]))
                .Filter(static bar => bar.Width > 0f && float.IsFinite(bar.Height) && bar.Height is not 0f);
        }
    }

    public sealed record Box(float At, Summary Summary) : Figure {
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<Datum> Data => [new(0, new Vector2(At, Summary.Median))];

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Interior(path, frame, pen);
            Seq<Seq<Vector2>>([new(At - half, Summary.Median), new(At + half, Summary.Median)], [new(At, Summary.Minimum), new(At, Summary.Lower)], [new(At, Summary.Upper), new(At, Summary.Maximum)])
                .Iter(whisker => new Path(whisker).Edges(path, frame, pen));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Body(frame).Iter(body => body.Interior(path, frame, pen));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => Body(frame).Exists(body => body.Hits(frame, local, reach));

        private Option<Region> Body(PlotFrame frame) => Half(frame) switch { var half => Region.Spanning(At - half, At + half, Summary.Lower, Summary.Upper) };

        private float Half(PlotFrame frame) => (float)Width * frame.Plane.Bandwidth / 2f;
    }

    public sealed record Field : Figure {
        internal Field(int columns, int rows, Samples values) => (Columns, Rows, Values) = (columns, rows, values);

        public int Columns { get; }
        public int Rows { get; }
        public Samples Values { get; }

        public static Fin<Field> Validated(int columns, int rows, Samples values)
            => Fault.Unless(columns > 0 && rows > 0 && Math.BigMul(columns, rows) == values.Values.Length, UIReason.Range, (columns, rows, values.Values.Length)).Map(_ => new Field(columns, rows, values));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, None), frame.Plane.Spans(PhysicalAxis.Vertical, None));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Contains(local, None, None);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.At(local)
               let column = int.Clamp(int.CreateSaturating(MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Horizontal, at.X) * Columns)), 0, Columns - 1)
               let row = int.Clamp(int.CreateSaturating(MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Vertical, at.Y) * Rows)), 0, Rows - 1)
               select new Datum((row * Columns) + column, frame.Plane.Valued([new Vector2((column + 0.5f) / Columns, (row + 0.5f) / Rows)])[0]);
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }
    }
}
