using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using NetTopologySuite.Simplify;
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

    internal Seq<SKPoint> Traced(Seq<SKPoint> knots, double[] at, float density)
        => (Spline.Filter(_ => knots.Count >= 3).Map(held => Splined(knots, at, density, held)) | Bump.Filter(_ => knots.Count >= 2).Map(along => Tabulated(knots, density, (index, step) => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index], (Vector2)knots[index + 1]);
            float middle = (along.Of(from) + along.Of(to)) / 2f;
            float rest = 1f - step;
            return (SKPoint)((rest * rest * rest * from) + (3f * rest * rest * step * along.With(from, middle)) + (3f * rest * step * step * along.With(to, middle)) + (step * step * step * to));
        }))).IfNone(knots);

    internal void Edges(SKPathBuilder path, Seq<SKPoint> knots, double[] at, float density, bool closed) {
        Option<Func<int, (SKPoint First, SKPoint Second, SKPoint End)>> controls = Spline.Filter(_ => knots.Count >= 3).Map(spline => {
            (CubicSpline across, CubicSpline up) = Curves(knots, at, spline);
            SKPoint Tangent(double t, double distance) => new((float)(across.Differentiate(t) * distance), (float)(up.Differentiate(t) * distance));
            return fun((int index) => {
                double third = (at[index] - at[index - 1]) / 3d;
                SKPoint next = knots[index];
                return (First: knots[index - 1] + Tangent(at[index - 1], third), Second: next - Tangent(at[index], third), End: next);
            });
        }) || Bump.Filter(_ => knots.Count >= 2).Map(along => fun((int index) => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index - 1], (Vector2)knots[index]);
            float middle = (along.Of(from) + along.Of(to)) / 2f;
            return (First: (SKPoint)along.With(from, middle), Second: (SKPoint)along.With(to, middle), End: (SKPoint)to);
        }));
        controls.Match(
            Some: segment => {
                path.MoveTo(knots[0]);
                Range(1, knots.Count - 1).ForEach(index => {
                    (SKPoint first, SKPoint second, SKPoint next) = segment(index);
                    path.CubicTo(first, second, next);
                });
                if (closed) path.Close();
            },
            None: () => path.AddPoly([.. knots.Count < 3
                ? knots
                : toSeq(DouglasPeuckerSimplifier.Simplify(GeometryFactory.Default.CreateLineString((closed ? knots + knots.Take(1) : knots).Coordinates), 0.5f / density).Coordinates).Map(static at => at.Point) switch {
                    var line => closed && line.Count > 1 ? line.Init : line,
                }], closed));
    }

    internal static double[] Chords(Seq<SKPoint> knots) => [.. knots.Zip(knots.Tail, static (from, to) => (double)SKPoint.Distance(from, to)).Scan(0d, static (length, step) => length + step)];

    private static Seq<SKPoint> Splined(Seq<SKPoint> knots, double[] at, float density, Func<double[], double[], CubicSpline> spline) {
        (CubicSpline across, CubicSpline up) = Curves(knots, at, spline);
        return Tabulated(knots, density, (index, step) => double.Lerp(at[index], at[index + 1], step) switch { var t => new SKPoint((float)across.Interpolate(t), (float)up.Interpolate(t)) });
    }

    private static (CubicSpline Across, CubicSpline Up) Curves(Seq<SKPoint> knots, double[] at, Func<double[], double[], CubicSpline> spline)
        => (spline(at, [.. knots.Map(static knot => (double)knot.X)]), spline(at, [.. knots.Map(static knot => (double)knot.Y)]));

    private static Seq<SKPoint> Tabulated(Seq<SKPoint> knots, float density, Func<int, float, SKPoint> at)
        => toSeq(from index in Enumerable.Range(0, knots.Count - 1)
                 let steps = int.Max(1, (int)MathF.Ceiling(SKPoint.Distance(knots[index], knots[index + 1]) * density))
                 from step in Enumerable.Range(0, steps)
                 select at(index, step / (float)steps)).Add(knots[knots.Count - 1]);
}

public sealed record Marker(GlyphSource Art, float Size);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Floor : IInterpolated<Floor> {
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

    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;

    internal virtual Seq<Marker> Art => [];

    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) => toSeq(from.Zip(to, (one, two) => Vector2.Lerp(one, two, progress)));

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T> => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Reach(Seq<SKPoint> line, SKPoint at) => line.IsEmpty ? float.PositiveInfinity : (float)DistanceComputer.PointToSegmentString(at.Coordinate, line.Coordinates);

    private static bool Inside(Seq<Seq<SKPoint>> rings, SKPoint at)
        => int.IsOddInteger(rings.Filter(static ring => !ring.IsEmpty).Count(ring => PointLocation.IsInRing(at.Coordinate, (ring + ring.Take(1)).Coordinates)));

    private static void Filled(SKPathBuilder path, Seq<Seq<SKPoint>> rings) {
        if (rings.Count > 1) path.FillType = SKPathFillType.EvenOdd;
        rings.Iter(ring => path.AddPoly([.. ring], close: true));
    }

    private static float Distance(SKPoint point, SKPoint local, Option<PhysicalAxis> along)
        => along.Match(Some: axis => MathF.Abs(axis.Of((Vector2)point - (Vector2)local)), None: () => SKPoint.Distance(point, local));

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
            => Ribbon(frame).Match(Some: ribbon => Filled(path, ribbon), None: () => {
                if (Closed) Outlined(path, frame, pen, closed: true);
            });

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => Inside(Ribbon(frame).IfNone(() => Closed ? Loops(frame, Pen.Hit, closing: false) : []), local) || Loops(frame, Pen.Hit, closing: true).Exists(line => Reach(line, local) <= reach);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => Indexed.Closest(Data, datum => Distance(frame.Point(datum.Value), local, along));

        internal override Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge)
            => Closed || edge.PointCount < 2
                ? []
                : Start.Map(marker => (Marker: marker, At: edge.GetPoint(0), Degrees: Turned(edge.GetPoint(1), edge.GetPoint(0)))).ToSeq()
                    + End.Map(marker => (Marker: marker, At: edge.LastPoint, Degrees: Turned(edge.GetPoint(edge.PointCount - 2), edge.LastPoint))).ToSeq();

        private void Outlined(SKPathBuilder path, PlotFrame frame, Pen pen, bool closed) {
            if (!Holes.IsEmpty) path.FillType = SKPathFillType.EvenOdd;
            Emitted(path, frame, pen, Vertices, closed);
            Holes.Iter(hole => Emitted(path, frame, pen, hole, closed: true));
        }

        private void Emitted(SKPathBuilder path, PlotFrame frame, Pen pen, Seq<Vector2> loop, bool closed) {
            Seq<SKPoint> knots = Knots(frame, pen, loop, closed);
            Interpolation.Edges(path, knots, Interpolation.Chords(knots), pen.Density, closed);
        }

        private Seq<Seq<SKPoint>> Loops(PlotFrame frame, Pen pen, bool closing)
            => Traced(frame, pen, Vertices, Closed, closing).Cons(Holes.Map(hole => Traced(frame, pen, hole, closed: true, closing)));

        private Seq<SKPoint> Traced(PlotFrame frame, Pen pen, Seq<Vector2> loop, bool closed, bool closing)
            => Knots(frame, pen, loop, closed) switch {
                var knots => Interpolation.Traced(knots, Interpolation.Chords(knots), pen.Density) switch { var line => closed && closing ? line + line.Take(1) : line },
            };

        private Seq<SKPoint> Knots(PlotFrame frame, Pen pen, Seq<Vector2> loop, bool closed)
            => (Interpolation == Interpolation.Linear, loop) switch {
                (true, [var from, var to]) when !closed && frame.Plane.Separable => pen.Snapped(frame.Point(from), frame.Point(to)) switch { var (start, end) => Seq(start, end) },
                (true, _) => toSeq(frame.Walked(loop.Map(frame.Plane.Fraction), closed, pen).DistinctUntilChanged()),
                _ => toSeq(frame.Points(loop).DistinctUntilChanged()),
            };

        private Option<Seq<Seq<SKPoint>>> Ribbon(PlotFrame frame)
            => Widths.Filter(widths => widths.Values.Length == Vertices.Count && Vertices.Count >= 2).Map(widths => {
                double[] distances = new double[widths.Values.Length];
                TensorPrimitives.ConvertTruncating(widths.Values.Span, distances);
                TensorPrimitives.Multiply(distances, 0.5d, distances);
                return VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString(frame.Points(Vertices).Coordinates), distances).Paths
                    .Bind(static ring => ring.Vertices.Cons(ring.Holes))
                    .Map(static ring => ring.Map(static at => (SKPoint)at));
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
            => Runs(frame, pen, Samples, Shared(frame, None)).Iter(run => Shaping(frame, pen).Edges(path, Knots(frame, pen, run), Abscissa(run), pen.Density, closed: false));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Filled(path, Outlines(frame, pen));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => Inside(Outlines(frame, Pen.Hit), local) || Runs(frame, Pen.Hit, Samples, Shared(frame, None)).Exists(run => Reach(Traced(frame, Pen.Hit, run), local) <= reach);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => frame.At(local).Bind(at => Samples.Nearest(Domain, at.X));

        private Seq<Seq<SKPoint>> Outlines(PlotFrame frame, Pen pen)
            => Fill.Map(floor => floor.Switch(
                (Curve: this, Frame: frame, Pen: pen),
                baseline: static (held, baseline) => held.Frame.Plane.Fraction(PhysicalAxis.Vertical, baseline.Value) switch {
                    var level => held.Curve.Runs(held.Frame, held.Pen, held.Curve.Samples, held.Curve.Shared(held.Frame, None))
                        .Map(run => held.Curve.Traced(held.Frame, held.Pen, run) + held.Frame.Walked([run[run.Count - 1] with { Y = level }, run[0] with { Y = level }], closed: false, held.Pen)),
                },
                lower: static (held, floor) => held.Curve.Shared(held.Frame, Some(floor.Samples)) switch {
                    var shared => toSeq(held.Curve.Runs(held.Frame, held.Pen, held.Curve.Samples, shared).Zip(held.Curve.Runs(held.Frame, held.Pen, floor.Samples, shared),
                        (upper, under) => held.Curve.Traced(held.Frame, held.Pen, upper) + held.Curve.Traced(held.Frame, held.Pen, under).Rev())),
                })).IfNone([]);

        private Seq<(int Start, int End)> Shared(PlotFrame frame, Option<Samples> paired) => Samples.Runs(Samples.Visible(frame, Domain), paired);

        private Seq<Seq<Vector2>> Runs(PlotFrame frame, Pen pen, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(frame, Domain, Columns(frame, pen), runs).Map(run => Step.Match(
                Some: step => toSeq(run.Window(2).SelectMany(pair => float.Lerp(pair[0].X, pair[1].X, (float)step) switch { var jump => Seq(pair[0], pair[0] with { X = jump }, pair[1] with { X = jump }) })).Add(run[run.Count - 1]),
                None: () => run));

        private Interpolation Shaping(PlotFrame frame, Pen pen) => Step.IsNone && Samples.Values.Length <= Columns(frame, pen) ? Interpolation : Interpolation.Linear;

        private Seq<SKPoint> Knots(PlotFrame frame, Pen pen, Seq<Vector2> run) => Shaping(frame, pen) == Interpolation.Linear ? frame.Walked(run, closed: false, pen) : frame.Projected(run);

        private Seq<SKPoint> Traced(PlotFrame frame, Pen pen, Seq<Vector2> run) => Shaping(frame, pen).Traced(Knots(frame, pen, run), Abscissa(run), pen.Density);

        private static double[] Abscissa(Seq<Vector2> run) => [.. run.Map(static at => (double)at.X)];

        private static float Columns(PlotFrame frame, Pen pen) => frame.Pixels(PhysicalAxis.Horizontal) * pen.Density;
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Traced(frame, pen).Iter(line => Interpolation.Linear.Edges(path, line, [], pen.Density, closed: false));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => Traced(frame, Pen.Hit).Exists(line => Reach(line, local) <= reach);

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.At(local)
               where Domain.Contains(at.X)
               let value = Function(at.X)
               where float.IsFinite(value) && float.IsFinite(frame.Plane.Fraction(PhysicalAxis.Vertical, value))
               select new Datum(0, new Vector2(at.X, value));

        private Seq<Seq<SKPoint>> Traced(PlotFrame frame, Pen pen) {
            PlotPlane plane = frame.Plane;
            Axis across = plane.Dimension(PhysicalAxis.Horizontal).IfNone(PlotPlane.Cartesian.Unit.X);
            Axis up = plane.Dimension(PhysicalAxis.Vertical).IfNone(PlotPlane.Cartesian.Unit.Y);
            float width = pen.Device.MapVector(frame.Matrix.MapVector(1f, 0f)).Length;
            float length = plane.Separable ? width : float.Max(width, pen.Device.MapVector(frame.Matrix.MapVector(0f, 1f)).Length);
            return (from visible in Some((Low: float.Max(Domain.Low, across.Domain.Low), High: float.Min(Domain.High, across.Domain.High)))
                    where visible.Low <= visible.High
                    let ends = Domain.From < Domain.To ? (First: visible.Low, Last: visible.High) : (First: visible.High, Last: visible.Low)
                    let start = across.Fraction(ends.First)
                    let end = across.Fraction(ends.Last)
                    let pixels = MathF.Abs(end - start) * length * plane.Length(PhysicalAxis.Horizontal)
                    where pixels is >= 0f and < int.MaxValue
                    let steps = int.Max(1, (int)MathF.Ceiling(pixels))
                    select toSeq(Enumerable.Range(0, steps + 1)
                        .Select(index => index switch {
                            0 => ends.First,
                            var last when last == steps => ends.Last,
                            _ => float.Clamp(across.Value(float.Lerp(start, end, index / (float)steps)), visible.Low, visible.High),
                        })
                        .DistinctUntilChanged()
                        .Select(at => (At: at, Value: float.IsFinite(at) ? Function(at) : float.NaN))
                        .Select(held => float.IsFinite(held.Value) ? new Vector2(across.Fraction(held.At), up.Fraction(held.Value)) : new Vector2(float.NaN))
                        .GroupAdjacent(static at => float.IsFinite(at.X) && float.IsFinite(at.Y))
                        .Where(static run => run.Key)
                        .Select(run => frame.Walked(toSeq(run), closed: false, pen)))).IfNone([]);
        }
    }

    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Dimension(Along).Iter(axis => axis.Ticks(Least(frame, pen)).Filter(tick => tick.Major == Major).Iter(tick => frame.Plane.GridLine(path, frame, pen, Along, axis.Fraction(tick.Value))));

        internal override float Weight(PlotFrame frame, Pen pen)
            => Major ? 1f : frame.Plane.Dimension(Along).Map(axis => axis.Ticks(Least(frame, pen)).Map(tick => axis.Fraction(tick.Value)).Window(2)
                .Select(pair => MathF.Abs(pair[1] - pair[0]) * frame.Pixels(Along)).DefaultIfEmpty(0f).Min())
                .Map(spacing => float.Clamp((spacing / pen.Spacing) - 1f, 0f, 1f)).IfNone(0f);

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
            => Indexed.Nearest(s_trees.GetValue(this, static points => {
                RBush<Indexed> tree = new();
                tree.BulkLoad(points.At.Map(static (at, index) => new Indexed(index, new RBush.Envelope(at.X, at.Y, at.X, at.Y))));
                return tree;
            }), frame, local, along, index => Distance(frame.Point(At[index]), local, along)).Map(index => new Datum(index, At[index]));

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame) => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (at, Sizes.Bind(sizes => sizes.At(index))));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Floor Floor { get; init; } = new Floor.Baseline(0f);
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<Datum> Data => Values.Data(Domain);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            (int start, int end) = Values.Visible(frame, Domain);
            toSeq(Range(start, end - start)).Choose(index => Bar(frame, index)).Iter(bar => bar.Interior(path, frame, pen));
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => frame.Valued(local).Bind(at => Values.Nearest(Domain, at.X)).Bind(datum => Bar(frame, datum.Index)).Exists(bar => bar.Hits(frame, local, reach));

        internal override Option<Datum> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along) => frame.At(local).Bind(at => Values.Nearest(Domain, at.X));

        private Option<Region> Bar(PlotFrame frame, int index) {
            float slot = Values.Slot(Domain);
            float half = (float)Width * frame.Plane.Bandwidth * MathF.Abs(slot) / 2f;
            float center = Values.Across(Domain, index);
            return from value in Values.At(index)
                   from floor in Floor.Switch(index, baseline: static (_, baseline) => Some(baseline.Value), lower: static (at, sampled) => sampled.Samples.At(at))
                   from bar in Region.Spanning(center - half, center + half, floor, value)
                   select bar;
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
               let column = int.Clamp((int)MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Horizontal, at.X) * Columns), 0, Columns - 1)
               let row = int.Clamp((int)MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Vertical, at.Y) * Rows), 0, Rows - 1)
               select new Datum((row * Columns) + column, frame.Plane.Valued(new Vector2((column + 0.5f) / Columns, (row + 0.5f) / Rows)));
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }
    }
}
