using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using Rasm.UI.Motion;
using Rasm.UI.Media;
using Rasm.UI.Typography;
using RBush;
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

    internal SKPoint[] Traced(SKPoint[] knots, Func<double[]> at, float density)
        => Controls(knots, at).Map(controls => (SKPoint[])[.. controls.SelectMany((held, index) => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index], (Vector2)knots[index + 1]);
            int steps = int.Max(1, int.CreateSaturating(MathF.Ceiling(Vector2.Distance(from, to) * density)));
            return Enumerable.Range(0, steps).Select(step => (SKPoint)Bezier(from, held.First, held.Second, to, step / (float)steps));
        }), knots[^1]]).IfNone(knots);

    internal void Edges(SKPathBuilder path, SKPoint[] knots, Func<double[]> at, float density, bool closed)
        => Controls(knots, at).Match(
            Some: controls => {
                path.MoveTo(knots[0]);
                controls.ForEach((held, index) => path.CubicTo(held.First, held.Second, knots[index + 1]));
                Some(path).Filter(_ => closed).Iter(static held => held.Close());
            },
            None: () => path.AddPoly(knots.Length < 3 ? knots : Thinned(knots, 2f * density), closed));

    internal static double[] Chords(SKPoint[] knots)
        => [.. SuperEnumerable.Scan(Enumerable.Range(0, knots.Length).Select(index => (double)SKPoint.Distance(knots[int.Max(0, index - 1)], knots[index])), static (length, step) => length + step)];

    private Option<(Vector2 First, Vector2 Second)[]> Controls(SKPoint[] knots, Func<double[]> at)
        => Spline.Filter(_ => knots.Length >= 3).Map(spline => Fitted(knots, at(), spline)) || Bump.Filter(_ => knots.Length >= 2).Map(along => Bumped(knots, along));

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

    private static Vector2 Bezier(Vector2 from, Vector2 first, Vector2 second, Vector2 to, float step) {
        float rest = 1f - step;
        return (rest * rest * rest * from) + (3f * rest * rest * step * first) + (3f * rest * step * step * second) + (step * step * step * to);
    }

    private static SKPoint[] Thinned(SKPoint[] knots, float cells) {
        Vector2[] cell = System.Array.ConvertAll(knots, at => Vector2.Round((Vector2)at * cells));
        int settled = System.Array.FindLastIndex(cell, held => held != cell[^1]);
        return [.. knots.Where((_, index) => index == 0 || index == knots.Length - 1 || (index <= settled && cell[index] != cell[index - 1]))];
    }
}

public sealed record Marker(GlyphSource Art, float Size);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Floor : IInterpolated<Floor> {
    internal Option<float> At(int index) => Switch(index, baseline: static (_, baseline) => Some(baseline.Value), lower: static (at, lower) => lower.Samples.At(at));

    public Option<Floor> Toward(Floor to, float progress)
        => Switch(
            (To: to, Progress: progress),
            baseline: static (held, from) => held.To is Baseline other ? Some<Floor>(new Baseline(float.Lerp(from.Value, other.Value, held.Progress))) : None,
            lower: static (held, from) => held.To is Lower other ? from.Samples.Toward(other.Samples, held.Progress).Map(static samples => (Floor)new Lower(samples)) : None);

    public sealed record Baseline(float Value) : Floor;

    public sealed record Lower(Samples Samples) : Floor;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Figure : IInterpolated<Figure> {
    private static readonly (float Low, float High) s_whole = (0f, 1f);

    public bool Continuous => this is Path or Curve or Graph;

    public virtual Seq<Datum> Data => [];

    public Option<Figure> Toward(Figure to, float progress)
        => Switch<(Figure To, float Progress), Option<Figure>>(
            (to, progress),
            path: static (held, source) => held.To is Path other && source.Vertices.Count == other.Vertices.Count && source.Holes.Map(static hole => hole.Count) == other.Holes.Map(static hole => hole.Count)
                ? Some<Figure>(other with {
                    Vertices = Lerped(source.Vertices, other.Vertices, held.Progress),
                    Holes = toSeq(source.Holes.Zip(other.Holes, (one, two) => Lerped(one, two, held.Progress))),
                    Widths = Blended(source.Widths, other.Widths, held.Progress),
                })
                : None,
            region: static (held, source) => held.To is Region other
                ? Some<Figure>(other with { First = Blended(source.First, other.First, held.Progress), Second = Blended(source.Second, other.Second, held.Progress) })
                : None,
            curve: static (held, source) => held.To is Curve other
                ? from domain in source.Domain.Toward(other.Domain, held.Progress)
                  from samples in source.Samples.Toward(other.Samples, held.Progress)
                  select (Figure)(other with { Domain = domain, Samples = samples, Fill = Blended(source.Fill, other.Fill, held.Progress) })
                : None,
            graph: static (held, source) => held.To is Graph other
                ? source.Domain.Toward(other.Domain, held.Progress).Map(domain => (Figure)(other with { Domain = domain, Function = at => float.Lerp(source.Function(at), other.Function(at), held.Progress) }))
                : None,
            grid: static (held, _) => held.To is Grid other ? Some<Figure>(other) : None,
            points: static (held, source) => held.To is Points other && source.At.Count == other.At.Count
                ? Some<Figure>(other with {
                    At = Lerped(source.At, other.At, held.Progress),
                    Values = Blended(source.Values, other.Values, held.Progress),
                    Sizes = Blended(source.Sizes, other.Sizes, held.Progress),
                    Opacity = Blended(source.Opacity, other.Opacity, held.Progress),
                })
                : None,
            bars: static (held, source) => held.To is Bars other
                ? from domain in source.Domain.Toward(other.Domain, held.Progress)
                  from values in source.Values.Toward(other.Values, held.Progress)
                  select (Figure)(other with { Domain = domain, Values = values, Floor = source.Floor.Toward(other.Floor, held.Progress).IfNone(other.Floor) })
                : None,
            box: static (held, source) => held.To is Box other
                ? source.Summary.Toward(other.Summary, held.Progress).Map(summary => (Figure)(other with { At = float.Lerp(source.At, other.At, held.Progress), Summary = summary }))
                : None,
            field: static (held, source) => held.To is Field other && source.Columns == other.Columns && source.Rows == other.Rows
                ? source.Values.Toward(other.Values, held.Progress).Map(values => (Figure)new Field(other.Columns, other.Rows, values))
                : None,
            label: static (held, source) => held.To is Label other ? source.Along.Toward(other.Along, held.Progress).Map(along => (Figure)(other with { Along = along })) : None);

    internal virtual void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual bool Hits(PlotFrame frame, SKPoint local, float reach) => false;

    internal virtual Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => None;

    internal virtual Option<Datum> Stepped(Option<Datum> from, Option<int> by, int sign) => Data.At(Target(from, by, sign, Data.Count));

    internal virtual int Shown(PlotPlane plane) => Data.Count(datum => plane.Contains(PhysicalAxis.Horizontal, None, datum.Value.X));

    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;

    internal virtual Seq<Marker> Art => [];

    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static int Target(Option<Datum> from, Option<int> by, int sign, int count)
        => int.Clamp(from.Bind(held => by.Map(stride => held.Index + (sign * stride))).IfNone(by.IsSome == sign > 0 ? 0 : count - 1), 0, int.Max(0, count - 1));

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) {
        Vector2[] blended = new Vector2[to.Count];
        TensorPrimitives.Lerp(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan()), progress, MemoryMarshal.Cast<Vector2, float>(blended.AsSpan()));
        return toSeq(blended);
    }

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T> => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Reach(SKPoint[] line, SKPoint at)
        => line.Length is 0 ? float.PositiveInfinity : TensorPrimitives.MinNumber<float>([.. Enumerable.Range(0, line.Length).Select(index => Apart(line[int.Max(0, index - 1)], line[index], at))]);

    private static float Apart(Vector2 from, Vector2 to, Vector2 at) {
        Vector2 edge = to - from;
        float along = edge.LengthSquared() switch { 0f => 0f, var length => float.Clamp(Vector2.Dot(at - from, edge) / length, 0f, 1f) };
        return Vector2.Distance(at, from + (edge * along));
    }

    internal static bool Inside(Seq<SKPoint[]> rings, SKPoint at)
        => int.IsOddInteger(rings.Sum(ring => Enumerable.Range(0, ring.Length).Count(index => Crossed(ring[index], ring[(index + 1) % ring.Length], at))));

    private static bool Crossed(SKPoint from, SKPoint to, SKPoint at) => from.Y > at.Y != to.Y > at.Y && at.X < from.X + ((to.X - from.X) * (at.Y - from.Y) / (to.Y - from.Y));

    private static void Filled(SKPathBuilder path, Seq<SKPoint[]> rings) {
        path.FillType = rings.Count > 1 ? SKPathFillType.EvenOdd : path.FillType;
        rings.Iter(ring => path.AddPoly(ring, close: true));
    }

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

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Outlined(path, frame, pen, Closed);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Ribbon(frame).Match(
                Some: ribbon => Filled(path, ribbon),
                None: () => Some(this).Filter(static held => held.Closed).Iter(held => held.Outlined(path, frame, pen, closed: true)));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) {
            Seq<SKPoint[]> loops = Vertices.Cons(Holes).Map((loop, index) => Traced(frame, loop, Closed || index > 0)).Strict();
            return Inside(Ribbon(frame).IfNone(() => Closed ? loops : []), local) || loops.Exists(line => Reach(line, local) <= reach);
        }

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => frame.Closest(Vertices, local, along).Map(index => new Datum(index, Vertices[index]));

        internal override Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge)
            => Closed || edge.PointCount < 2
                ? []
                : Start.Map(marker => (Marker: marker, At: edge.GetPoint(0), Degrees: Turned(edge.GetPoint(1), edge.GetPoint(0)))).ToSeq()
                    + End.Map(marker => (Marker: marker, At: edge.LastPoint, Degrees: Turned(edge.GetPoint(edge.PointCount - 2), edge.LastPoint))).ToSeq();

        private void Outlined(SKPathBuilder path, PlotFrame frame, Pen pen, bool closed) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsIterable().Iter((loop, index) => {
                SKPoint[] knots = Knots(frame, pen, loop, closed || index > 0);
                Interpolation.Edges(path, knots, () => Interpolation.Chords(knots), pen.Density, closed || index > 0);
            });
        }

        private SKPoint[] Traced(PlotFrame frame, Seq<Vector2> loop, bool closed) {
            SKPoint[] knots = Knots(frame, Pen.Hit, loop, closed);
            SKPoint[] line = Interpolation.Traced(knots, () => Interpolation.Chords(knots), Pen.Hit.Density);
            return [.. line, .. closed ? line.Take(1) : []];
        }

        private SKPoint[] Knots(PlotFrame frame, Pen pen, Seq<Vector2> loop, bool closed)
            => (Interpolation == Interpolation.Linear, loop) switch {
                (_, []) => [],
                (true, [var from, var to]) when !closed && frame.Plane.Separable => pen.Snapped(frame.Point(from), frame.Point(to)) switch { var (start, end) => [start, end] },
                (true, _) => frame.Walked(frame.Plane.Fractions(loop.AsSpan()), closed, pen),
                _ => [.. frame.Placed(loop).DistinctUntilChanged()],
            };

        private Option<Seq<SKPoint[]>> Ribbon(PlotFrame frame)
            => Widths.Filter(widths => widths.Values.Length == Vertices.Count && Vertices.Count >= 2).Map(widths => {
                double[] distances = new double[widths.Values.Length];
                TensorPrimitives.ConvertTruncating(widths.Values.Span, distances);
                TensorPrimitives.Multiply(distances, 0.5d, distances);
                return VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString(System.Array.ConvertAll(frame.Placed(Vertices), static at => at.Coordinate)), distances).Paths
                    .Bind(static ring => ring.Vertices.Cons(ring.Holes))
                    .Map(static ring => MemoryMarshal.Cast<Vector2, SKPoint>(ring.AsSpan()).ToArray());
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

        public override Seq<Datum> Data => Samples.Data(Domain);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Lines(frame, pen, Samples, Runs(frame, s_whole, None)).Iter(line => Shaping(frame, pen).Edges(path, Knots(frame, pen, line), () => Abscissa(line), pen.Density, closed: false));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Filled(path, Outlines(frame, pen, s_whole));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => (Shaping(frame, Pen.Hit) == Interpolation.Linear ? frame.Window(local, reach) : Some(s_whole)).Exists(window =>
                Inside(Outlines(frame, Pen.Hit, window), local) || Lines(frame, Pen.Hit, Samples, Runs(frame, window, None)).Exists(line => Reach(Traced(frame, Pen.Hit, line), local) <= reach));

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => frame.At(local).Bind(at => Samples.Nearest(Domain, at.X));

        internal override Option<Datum> Stepped(Option<Datum> from, Option<int> by, int sign) => Samples.Settled(Domain, Target(from, by, sign, Samples.Values.Length), sign);

        internal override int Shown(PlotPlane plane) => Samples.Shown(plane, Domain);

        private Seq<SKPoint[]> Outlines(PlotFrame frame, Pen pen, (float Low, float High) window)
            => Fill.Map(floor => floor.Switch(
                (Curve: this, Frame: frame, Pen: pen, Window: window),
                baseline: static (held, baseline) => held.Frame.Plane.Fraction(PhysicalAxis.Vertical, baseline.Value) switch {
                    var level => held.Curve.Lines(held.Frame, held.Pen, held.Curve.Samples, held.Curve.Runs(held.Frame, held.Window, None)).Map(line => (SKPoint[])[
                        .. held.Curve.Traced(held.Frame, held.Pen, line),
                        .. held.Frame.Walked([line[^1] with { Y = level }, line[0] with { Y = level }], closed: false, held.Pen),
                    ]),
                },
                lower: static (held, floor) => held.Curve.Runs(held.Frame, held.Window, Some(floor.Samples)) switch {
                    var shared => toSeq(held.Curve.Lines(held.Frame, held.Pen, held.Curve.Samples, shared).Zip(held.Curve.Lines(held.Frame, held.Pen, floor.Samples, shared), (upper, under) => (SKPoint[])[
                        .. held.Curve.Traced(held.Frame, held.Pen, upper),
                        .. Enumerable.Reverse(held.Curve.Traced(held.Frame, held.Pen, under)),
                    ])),
                }).Strict()).IfNone([]);

        private Seq<(int Start, int End)> Runs(PlotFrame frame, (float Low, float High) window, Option<Samples> paired)
            => Samples.Runs(Samples.Visible(frame.Plane, Domain, window)) switch { var runs => paired.Map(other => runs.Bind(other.Runs)).IfNone(runs) };

        private Seq<Vector2[]> Lines(PlotFrame frame, Pen pen, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(frame.Plane, Domain, Columns(frame, pen), runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. Enumerable.Range(1, line.Length - 1).SelectMany(index => float.Lerp(line[index - 1].X, line[index].X, (float)step) switch {
                        var jump => (Vector2[])[line[index - 1], line[index - 1] with { X = jump }, line[index] with { X = jump }],
                    }),
                    line[^1],
                ]).IfNone(line)).Strict();

        private Interpolation Shaping(PlotFrame frame, Pen pen) => Step.IsNone && Samples.Values.Length <= Columns(frame, pen) ? Interpolation : Interpolation.Linear;

        private SKPoint[] Knots(PlotFrame frame, Pen pen, Vector2[] line) => Shaping(frame, pen) == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line);

        private SKPoint[] Traced(PlotFrame frame, Pen pen, Vector2[] line) => Shaping(frame, pen).Traced(Knots(frame, pen, line), () => Abscissa(line), pen.Density);

        private static double[] Abscissa(Vector2[] line) => System.Array.ConvertAll(line, static at => (double)at.X);

        private static float Columns(PlotFrame frame, Pen pen) => frame.Pixels(PhysicalAxis.Horizontal) * pen.Density;
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Traced(frame, pen, Across(frame).Domain).Iter(line => Interpolation.Linear.Edges(path, line, static () => [], pen.Density, closed: false));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => (from window in frame.Window(local, reach)
                let across = Across(frame)
                from shown in AxisRange.Validated(across.Value(window.Low), across.Value(window.High)).ToOption()
                select Traced(frame, Pen.Hit, shown)).Exists(lines => lines.Exists(line => Reach(line, local) <= reach));

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.At(local)
               where Domain.Contains(at.X)
               let value = Function(at.X)
               where float.IsFinite(value) && float.IsFinite(frame.Plane.Fraction(PhysicalAxis.Vertical, value))
               select new Datum(0, new Vector2(at.X, value));

        private static Axis Across(PlotFrame frame) => frame.Plane.Dimension(PhysicalAxis.Horizontal).IfNone(PlotPlane.Cartesian.Unit.X);

        private Seq<SKPoint[]> Traced(PlotFrame frame, Pen pen, AxisRange shown) {
            Axis across = Across(frame);
            float width = pen.Device.MapVector(frame.Matrix.MapVector(1f, 0f)).Length;
            float length = frame.Plane.Separable ? width : float.Max(width, pen.Device.MapVector(frame.Matrix.MapVector(0f, 1f)).Length);
            return (from visible in Some((Low: float.Max(Domain.Low, float.Max(shown.Low, across.Domain.Low)), High: float.Min(Domain.High, float.Min(shown.High, across.Domain.High))))
                    where visible.Low <= visible.High
                    let ends = Domain.From < Domain.To ? (First: visible.Low, Last: visible.High) : (First: visible.High, Last: visible.Low)
                    let span = (Start: across.Fraction(ends.First), End: across.Fraction(ends.Last))
                    let pixels = MathF.Abs(span.End - span.Start) * length * frame.Plane.Length(PhysicalAxis.Horizontal)
                    where pixels is >= 0f and < int.MaxValue
                    select Evaluated(across, visible, ends, span, int.Max(1, (int)MathF.Ceiling(pixels)))).Map(line => {
                        Vector2[] points = frame.Plane.Fractions(line.At, line.Values);
                        return new Samples(System.Array.ConvertAll(points, static at => at.X + at.Y)).Runs((0, points.Length)).Map(run => frame.Walked(points[run.Start..run.End], closed: false, pen)).Strict();
                    }).IfNone([]);
        }

        private (float[] At, float[] Values) Evaluated(Axis across, (float Low, float High) visible, (float First, float Last) ends, (float Start, float End) span, int steps) {
            float[] inner = [.. Enumerable.Range(1, steps - 1).Select(index => float.Lerp(span.Start, span.End, index / (float)steps))];
            across.Values(inner);
            TensorPrimitives.Clamp(inner, visible.Low, visible.High, inner);
            float[] at = [.. ((float[])[ends.First, .. inner, ends.Last]).DistinctUntilChanged()];
            return (at, System.Array.ConvertAll(at, held => float.IsFinite(held) ? Function(held) : float.NaN));
        }
    }

    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => System.Array.ForEach(Placed(frame, pen, tick => tick.Major == Major), at => frame.Plane.GridLine(path, frame, pen, Along, at));

        internal override float Weight(PlotFrame frame, Pen pen) => Major ? 1f : Faded(frame, pen, Placed(frame, pen, static _ => true));

        private float Faded(PlotFrame frame, Pen pen, float[] places) {
            float[] apart = new float[int.Max(0, places.Length - 1)];
            TensorPrimitives.Subtract(places.AsSpan(places.Length - apart.Length), places.AsSpan(0, apart.Length), apart);
            return apart.Length is 0 ? 0f : float.Clamp((MathF.Abs(TensorPrimitives.MinMagnitude<float>(apart)) * frame.Pixels(Along) / pen.Spacing) - 1f, 0f, 1f);
        }

        private float[] Placed(PlotFrame frame, Pen pen, Func<Tick, bool> shown) {
            float[] places = frame.Plane.Dimension(Along).Map(axis => axis.Ticks(Least(frame, pen)).Filter(shown)).IfNone([]).Map(static tick => tick.Value).ToArray();
            frame.Plane.Fractions(Along, places);
            return places;
        }

        private float Least(PlotFrame frame, Pen pen) => Spacing.IfNone(pen.Spacing) / frame.Pixels(Along);
    }

    public sealed record Points(Seq<Vector2> At) : Figure {
        private static readonly ConditionalWeakTable<Points, RBush<Indexed>> s_trees = [];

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

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => Nearest(frame, local, None).Exists(datum => SKPoint.Distance(frame.Point(datum.Value), local) <= reach);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => (frame.Plane.Separable
                ? Indexed.Nearest(s_trees.GetValue(this, static points => Indexed.Tree(points.At)), frame, local, along, index => PlotFrame.Apart(frame.Point(At[index]), local, along))
                : frame.Closest(At, local, along)).Map(index => new Datum(index, At[index]));

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame) => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (at, Sizes.Bind(sizes => sizes.At(index))));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Floor Floor { get; init; } = new Floor.Baseline(0f);
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<Datum> Data => Values.Data(Domain);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            PlotPlane plane = frame.Plane;
            (int start, int end) = Values.Visible(plane, Domain, s_whole);
            Enumerable.Range(start, end - start).ForEach(index => Bar(plane, index).Iter(bar =>
                plane.Enclose(path, frame, pen, plane.Spans(PhysicalAxis.Horizontal, bar.Left, bar.Right), plane.Spans(PhysicalAxis.Vertical, bar.Top, bar.Bottom))));
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => (from at in frame.Valued(local)
                from datum in Values.Nearest(Domain, at.X)
                from bar in Bar(frame.Plane, datum.Index)
                from region in Region.Spanning(bar.Left, bar.Right, bar.Top, bar.Bottom)
                select region).Exists(region => region.Hits(frame, local, reach));

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => frame.At(local).Bind(at => Values.Nearest(Domain, at.X));

        internal override Option<Datum> Stepped(Option<Datum> from, Option<int> by, int sign) => Values.Settled(Domain, Target(from, by, sign, Values.Values.Length), sign);

        internal override int Shown(PlotPlane plane) => Values.Shown(plane, Domain);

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

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => Data.Head;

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
               select new Datum((row * Columns) + column, frame.Plane.Valued(new Vector2((column + 0.5f) / Columns, (row + 0.5f) / Rows)));
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }
    }
}
