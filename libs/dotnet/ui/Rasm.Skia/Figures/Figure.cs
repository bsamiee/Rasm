using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics;
using MathNet.Numerics.Statistics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Operation.Buffer;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Text;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Marker(Icon Icon, float Size);

internal sealed record HitPath(Figure Figure, PlotFrame Frame, float Radius) : HitShape {
    internal Fin<Outline> Built() {
        if (Radius is 0f) return Outline.Of(path => Figure.Interior(path, Frame, Pen.Hit));
        using SKPath edges = Outline.Built(path => Figure.Edges(path, Frame, Pen.Hit));
        using SKPaint stroke = new() { Style = SKPaintStyle.Stroke, StrokeWidth = Radius * 2f, StrokeCap = SKStrokeCap.Round, StrokeJoin = SKStrokeJoin.Round };
        using SKPathBuilder path = new();
        return stroke.GetFillPath(edges, path) ? new Outline(path.Detach()) : Fault.Of(SkiaReason.Refused, (edges.Bounds, Radius));
    }
}

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, DataPoint> Data) {
    public Option<Vector2> Position { get; init; }
    public Option<PlotChannel> Channel { get; init; }
}

public closed record Figure : IInterpolated<Figure> {
    public sealed record Region : Figure {
        public Option<AxisRange> First { get; init; }
        public Option<AxisRange> Second { get; init; }

        public static Option<Region> Spanning(SKRect bounds)
            => (AxisRange.Validated(bounds.Left, bounds.Right), AxisRange.Validated(bounds.Top, bounds.Bottom))
                .Apply(static (across, up) => new Region { First = across, Second = up }).As().ToOption();

        public static Region Across(PhysicalAxis along, AxisRange span, Option<AxisRange> cross = default)
            => along.Map(horizontal: new Region { First = span, Second = cross }, vertical: new Region { First = cross, Second = span });

        public override DataExtent Extent(PhysicalAxis along) => along.Map(horizontal: First, vertical: Second).Map(static range => DataExtent.Of(range.From, range.To)).IfNone(DataExtent.Empty);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Ruler(PhysicalAxis.Horizontal).Spans(First), frame.Plane.Ruler(PhysicalAxis.Vertical).Spans(Second));
    }

    public sealed record Points(Seq<Vector2> At) : Figure {
        public Option<Samples> Values { get; init; }
        public Option<Axis> Intensity { get; init; }
        public Option<Samples> Sizes { get; init; }
        public Option<Samples> Opacity { get; init; }
        public Option<Marker> Marker { get; init; }

        public Points(Samples across, Samples up) : this(Paired(across.Items.AsSpan(), up.Items.AsSpan())) { }

        private static Seq<Vector2> Paired(ReadOnlySpan<float> across, ReadOnlySpan<float> up) {
            if (across.IsEmpty || up.IsEmpty) return [];
            Vector2[] points = new Vector2[int.Min(across.Length, up.Length)];
            Span2D<float> coordinates = MemoryMarshal.Cast<Vector2, float>(points.AsSpan()).AsSpan2D(points.Length, 2);
            across[..points.Length].CopyTo(coordinates.GetColumn(PhysicalAxis.Horizontal.Key));
            up[..points.Length].CopyTo(coordinates.GetColumn(PhysicalAxis.Vertical.Key));
            return points.ToSeqUnsafe();
        }

        internal bool UsesSprites => Marker.IsSome || Sizes.IsSome || Values.IsSome || Opacity.IsSome;

        public bool Equals([NotNullWhen(true)] Points? other)
            => other is not null && base.Equals(other) && Same(At, other.At) && (Values, Intensity, Sizes, Opacity, Marker) == (other.Values, other.Intensity, other.Sizes, other.Opacity, other.Marker);

        public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), At, Values, Intensity, Sizes, Opacity, Marker);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Dots(frame).Iter(held => held.Size.Match(Some: size => path.AddCircle(held.At.X, held.At.Y, size * pen.Icon / 2f), None: () => {
            path.MoveTo(held.At);
            path.LineTo(held.At);
        }));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Dots(frame).Iter(held => held.Size.Iter(size => path.AddCircle(held.At.X, held.At.Y, size * pen.Icon / 2f)));

        internal float Diameter(int index, float stroke, float icon)
            => Marker.Map(static marker => marker.Size).IfNone(() => Sizes.Bind(sizes => sizes.At(index)).Map(size => size * icon).IfNone(stroke));

        internal float OpacityAt(int index) => Opacity.Bind(samples => samples.At(index)).IfNone(1f);

        internal bool StampsHit(PlotFrame frame, SKPoint local, float reach, float halfStroke, float icon) {
            float widest = Marker.Map(static marker => marker.Size / 2f)
                .IfNone(() => Sizes.Map(sizes => float.MaxNumber(halfStroke, sizes.Extent.High * icon / 2f)).IfNone(halfStroke));
            return Placeable(local) && reach is >= 0f and < float.PositiveInfinity && widest is >= 0f and < float.PositiveInfinity
                && Displayed(frame, local) is (var dots, var at) && dots.Covers(at, reach + widest, (index, apart) => {
                    float radius = Diameter(index, 2f * halfStroke, icon) / 2f;
                    return radius is >= 0f and < float.PositiveInfinity && (!UsesSprites || radius > 0f) && OpacityAt(index) > 0f && apart <= reach + radius;
                });
        }

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame)
            => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (At: at, Size: Sizes.Bind(sizes => sizes.At(index)))).Filter(static held => Placeable(held.At));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Samples Floor { get; init; } = 0f;
        public Fraction Width { get; init; } = Fraction.MaxValue;
        public Factor MinimumPixels { get; init; } = Factor.Unit;

        public Bars(Samples values) : this(values.Indexed, values) { }

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static bars => bars.Values.Spanned(bars.Domain, 0.5d), vertical: static bars => bars.Floor.Extent.Joined(bars.Values.Extent));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => new BarColumns(this, frame).Enclose(path, pen);

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted) {
            BarColumns columns = new(this, frame);
            return columns.Single ? base.Closest(frame, local, along, reach, admitted)
                : columns.Closest(local, along.IfNone(PhysicalAxis.Horizontal), reach, admitted);
        }
    }

    public sealed record Box : Figure {
        public float At { get; init; }
        public float Minimum { get; }
        public float Lower { get; }
        public float Median { get; }
        public float Upper { get; }
        public float Maximum { get; }
        public Fraction Width { get; init; } = Fraction.MaxValue;

        private Box(float at, float minimum, float lower, float median, float upper, float maximum)
            => (At, Minimum, Lower, Median, Upper, Maximum) = (at, minimum, lower, median, upper, maximum);

        [MethodShape]
        public static Fin<Box> Validated(float at, float minimum, float lower, float median, float upper, float maximum)
            => Fault.Unless(float.IsFinite(minimum) && float.IsFinite(maximum) && minimum <= lower && lower <= median && median <= upper && upper <= maximum,
                SkiaReason.Order, (minimum, lower, median, upper, maximum)).Map(_ => new Box(at, minimum, lower, median, upper, maximum));

        public static Fin<Box> Of(float at, Samples samples)
            => Fault.Unless(samples.FiniteCount > 0, SkiaReason.Missing, samples.Items.Length)
                .Map(_ => ArrayStatistics.FiveNumberSummaryInplace([.. samples.Items.Where(float.IsFinite).Select(static value => (double)value)]))
                .Bind(five => Validated(at, (float)five[0], (float)five[1], (float)five[2], (float)five[3], (float)five[4]));

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static box => DataExtent.Of(box.At - (float)box.Width / 2f, box.At + (float)box.Width / 2f),
                vertical: static box => DataExtent.Of(box.Minimum, box.Maximum));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Interior(path, frame, pen);
            Seq<Seq<Vector2>>([new(At - half, Median), new(At + half, Median)], [new(At, Minimum), new(At, Lower)], [new(At, Upper), new(At, Maximum)])
                .Iter(whisker => new Path(whisker).Edges(path, frame, pen));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Region.Spanning(new SKRect(At - half, Lower, At + half, Upper)).Iter(body => body.Interior(path, frame, pen));
        }

        private float Half(PlotFrame frame) => (float)Width * frame.Plane.Bandwidth / 2f;
    }

    public sealed record Field : Figure {
        public int Columns { get; }
        public int Rows { get; }
        public Samples Values { get; }
        public Option<Axis> Intensity { get; init; }

        internal Field(int columns, int rows, Samples values) => (Columns, Rows, Values) = (columns, rows, values);

        [MethodShape]
        public static Fin<Field> Validated(int columns, int rows, Samples values)
            => Fault.Unless(columns > 0 && rows > 0 && Math.BigMul(columns, rows) == values.Items.Length, SkiaReason.Range, (columns, rows, values.Items.Length))
                .Map(_ => new Field(columns, rows, values));

        public Option<float> Cell(int index) => index < Values.Items.Length ? Values.At(index).Filter(float.IsFinite) : None;

        private protected override Seq<DataPoint> Read(PlotPlane plane) => toSeq(Enumerable.Range(0, Values.Items.Length)).Choose(index => Reading(plane, index));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) { }
        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => new Region().Interior(path, frame, pen);

        internal override Option<DataPoint> Walked(PlotPlane plane, Bearing toward, Option<DataPoint> from) {
            int length = toward.Along.Map(horizontal: Columns, vertical: Rows);
            int sign = toward.Along.Map(horizontal: toward.Sign, vertical: -toward.Sign);
            Option<int> stride = toward.Granularity.Distance(1f, length).Map(static distance => (int)distance);
            int index = from.Map(static datum => datum.Index).IfNone(Rows / 2 * Columns + Columns / 2);
            int step = toward.Along.Map(horizontal: 1, vertical: Columns);
            int origin = toward.Along.Map(horizontal: index % Columns, vertical: index / Columns);
            int offset = Target(from.Map(_ => origin), stride, sign, 0, length - 1);
            int direction = stride.IsSome ? sign : -sign;
            int reach = direction > 0 ? length - offset : offset + 1;
            return toSeq(Range(0, reach)).Choose(at => Reading(plane, index + (offset - origin + direction * at) * step)).Head || from;
        }

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => from at in frame.Fractions(local)
               where AxisRange.Unit.Contains(at.X) && AxisRange.Unit.Contains(at.Y)
               from datum in Reading(frame.Plane, GridIndex(at.Y, Rows) * Columns + GridIndex(at.X, Columns))
               where admitted(datum.Value)
               select datum;

        private Option<DataPoint> Reading(PlotPlane plane, int index)
            => Cell(index).Map(value => new DataPoint(index, new Vector2(plane.Value(PhysicalAxis.Horizontal, (index % Columns + 0.5f) / Columns),
                plane.Value(PhysicalAxis.Vertical, (index / Columns + 0.5f) / Rows))) { Intensity = value });

        private static int GridIndex(float share, int count) => int.Clamp(int.CreateSaturating(float.Floor(share * count)), 0, count - 1);
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }
        public float Normal { get; init; }

        public override DataExtent Extent(PhysicalAxis along) => Along.Extent(along);
    }

    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public bool Straight { get; init; }
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        public bool Equals([NotNullWhen(true)] Path? other)
            => other is not null && base.Equals(other) && Same(Vertices, other.Vertices) && (Closed, Interpolation, Straight, Start, End, Widths, Holes)
                == (other.Closed, other.Interpolation, other.Straight, other.Start, other.End, other.Widths, other.Holes);

        public override int GetHashCode() => HashCode.Combine(base.GetHashCode(), Vertices, Closed, HashCode.Combine(Interpolation, Straight, Start, End), Widths, Holes);

        public static Seq<Path> Of(NetTopologySuite.Geometries.Geometry geometry) {
            return geometry switch {
                { IsEmpty: true } => [],
                Polygon polygon => [new Path(Ring(polygon.ExteriorRing)) { Closed = true, Holes = toSeq(polygon.InteriorRings).Map(Ring) }],
                LineString line => [new Path(Ring(line)) { Closed = line.IsClosed }],
                GeometryCollection collection => toSeq(collection.Geometries).Bind(Of),
                _ => [],
            };

            static Seq<Vector2> Ring(LineString line)
                => toSeq(Range(0, line.NumPoints - (line.IsClosed ? 1 : 0)))
                    .Map(index => new Vector2((float)line.CoordinateSequence.GetX(index), (float)line.CoordinateSequence.GetY(index))).Strict();
        }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                Vector2[] placed = !Straight && frame.Plane is PlotPlane.Polar ? frame.Plane.Fractions([.. loop]) : frame.Plane.Wrapped(loop);
                Seq<Vector2[]> lines = placed switch {
                    _ when !closed => Unbroken(placed),
                    [var first, _, .., var last] when first == last && Interpolation != Interpolation.Bezier => [placed[..^1]],
                    _ => [placed],
                };
                lines.Iter(line => {
                    bool follow = Interpolation == Interpolation.Linear && !Straight;
                    SKPoint[] knots = follow ? frame.Edge(line, closed, pen) : frame.Projected(line);
                    Interpolation.Edges(path, follow || Interpolation == Interpolation.Bezier ? knots : [.. knots.DistinctUntilChanged()], closed);
                });
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => (from widths in Widths
                where widths.Items.Length == Vertices.Count
                let spine = frame.Placed(Vertices).Zip(widths.Items).ToArray()
                let runs = Samples.Runs(System.Array.ConvertAll(spine, static held => Placeable(held.First) && float.IsFinite(held.Second)), 0, spine.Length)
                select runs.Filter(static run => run.End - run.Start >= 2).Bind(run => {
                    (SKPoint First, float Second)[] section = spine[run.Start..run.End];
                    return Of(VariableBuffer.Buffer(GeometryFactory.Default.CreateLineString(System.Array.ConvertAll(section, static held => new Coordinate(held.First.X, held.First.Y))),
                        System.Array.ConvertAll(section, static held => held.Second / 2d))).Bind(static ring => ring.Vertices.Cons(ring.Holes));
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
        public Option<Samples> Fill { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;

        public Curve(Samples samples) : this(samples.Indexed, samples) { }
        public Curve(AxisRange domain, Func<float, float> function, int samples = 256) : this(domain, new Samples(domain, function, int.Max(2, samples))) { }

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static curve => curve.Samples.Spanned(curve.Domain, 0d),
                vertical: static curve => curve.Fill.Map(static floor => floor.Extent).IfNone(DataExtent.Empty).Joined(curve.Samples.Extent));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Trace(path, frame, pen, None);
        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Fill.Iter(floor => Trace(path, frame, pen, floor));

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => Samples.Function.Filter(_ => !along.Exists(static axis => axis == PhysicalAxis.Vertical)).Match(
                Some: function => from at in frame.At(local)
                                  where Domain.Contains(at.X)
                                  let value = new Vector2(at.X, function(at.X))
                                  where float.IsFinite(value.Y) && admitted(value)
                                  select new DataPoint(0, value),
                None: () => base.Closest(frame, local, along, reach, admitted));

        private Unit Trace(SKPathBuilder path, PlotFrame frame, Pen pen, Option<Samples> fill) {
            float columns = float.Max(1f, frame.Pixels(PhysicalAxis.Horizontal, pen.Device));
            Option<Samples> paired = fill.Filter(static floor => floor.Items.Length is not 1);
            (Seq<Vector2[]> tops, Seq<Vector2[]> bottoms, Interpolation shape) = Samples.Function.Filter(_ => paired.IsNone).Match(
                Some: function => (Read(function), Seq<Vector2[]>(), Interpolation.Linear),
                None: () => Decimated());
            return fill.Match(
                Some: floor => tops.Zip(paired.IsSome ? bottoms : Levelled(Axis.Bounded(frame.Plane.Fraction(PhysicalAxis.Vertical, floor.Items[0])))).Iter(pair => {
                    Follow(pair.First, shape, reversed: false);
                    Follow(pair.Second, paired.IsSome ? shape : Interpolation.Linear, reversed: true);
                    path.Close();
                }),
                None: () => tops.Iter(line => Follow(line, shape, reversed: false)));

            Seq<Vector2[]> Levelled(float at) => float.IsFinite(at) ? tops.Map(line => (Vector2[])[line[0] with { Y = at }, line[^1] with { Y = at }]) : [];

            (Seq<Vector2[]>, Seq<Vector2[]>, Interpolation) Decimated() {
                Option<Axis> vertical = frame.Plane.Dimension(PhysicalAxis.Vertical);
                Samples upper = Samples.On(vertical);
                Option<Samples> lower = paired.Map(levels => levels.On(vertical));
                (int first, int last) = upper.Visible(frame.Plane, Domain);
                Seq<(int Start, int End)> runs = lower.Fold(upper.Runs((first, last)), static (held, samples) => held.Bind(samples.Runs));
                return (Lines(upper, runs), lower.Map(samples => Lines(samples, runs)).IfNone([]), Step.IsNone && last - first <= columns ? Interpolation : Interpolation.Linear);
            }

            Seq<Vector2[]> Lines(Samples samples, Seq<(int Start, int End)> runs)
                => Step.Fold(samples.Decimated(frame.Plane, Domain, columns, runs), static (lines, step) => lines.Map<Vector2[]>(line => [
                    .. line.Window(2, pair => Stair(pair[0], pair[1], float.Lerp(pair[0].X, pair[1].X, (float)step))).SelectMany(static stair => stair),
                    line[^1],
                ]).Strict());

            static Vector2[] Stair(Vector2 start, Vector2 end, float jump) => [start, start with { X = jump }, end with { X = jump }];

            Seq<Vector2[]> Read(Func<float, float> function) {
                Axis across = frame.Plane.Ruler(PhysicalAxis.Horizontal);
                (float low, float high) = (float.Max(Domain.Low, across.Domain.Low), float.Min(Domain.High, across.Domain.High));
                (float start, float end) = Domain.Span > 0f ? (across.Fraction(low), across.Fraction(high)) : (across.Fraction(high), across.Fraction(low));
                float pixels = MathF.Abs(end - start) * (frame.Plane.Separable ? columns : float.Max(columns, frame.Pixels(PhysicalAxis.Vertical, pen.Device)));
                if (low > high || pixels is not (>= 0f and < int.MaxValue)) return [];
                int steps = int.Max(1, (int)MathF.Ceiling(pixels));
                float[] at = Generate.LinearSpacedMap(steps + 1, start, end, static share => (float)share);
                TensorPrimitives.Clamp(across.Values(at), low, high, at);
                return Unbroken(frame.Plane.Fractions([.. at.DistinctUntilChanged().Select(x => new Vector2(x, float.IsFinite(x) ? function(x) : float.NaN))]));
            }

            void Follow(Vector2[] line, Interpolation along, bool reversed)
                => along.Edges(path, along == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line), closed: false, reversed: reversed, samples: line);
        }
    }

    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }
        public Option<Seq<Tick>> Ticks { get; init; }
        public AxisRange Across { get; init; } = AxisRange.Unit;
        internal Option<Seq<(float Share, bool Major)>> Positions { get; init; }

        public static Grid At(PhysicalAxis along, params Seq<float> values)
            => new(along) { Ticks = values.Map(static value => new Tick(Samples.Canonical(value), Major: true)).Strict() };

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Placed(frame, pen).Filter(tick => tick.Major == Major).Iter(tick => frame.Plane.GridLine(path, frame, pen, Along, tick.Share, Across));

        internal override float Weight(PlotFrame frame, Pen pen) {
            float spacing = Spacing.IfNone(pen.Spacing);
            if (Major || !(spacing > 0f) || (Spacing.IsNone && (Ticks.IsSome || Positions.IsSome))) return 1f;
            float pixels = frame.Pixels(Along);
            return float.Clamp(Placed(frame, pen).Map(static tick => tick.Share).Distinct().Order()
                .Window(2, pair => (pair[1] - pair[0]) * pixels / spacing - 1f).DefaultIfEmpty(1f).Min(), 0f, 1f);
        }

        private Seq<(float Share, bool Major)> Placed(PlotFrame frame, Pen pen)
            => Positions.IfNone(() => frame.Plane.Dimension(Along)
                .Map(axis => axis.Placed(Ticks, Spacing.IfNone(pen.Spacing) / frame.Pixels(Along)).Map(static tick => (tick.Share, tick.Major))).IfNone([]));
    }

    private static readonly DerivedCache<Figure, PlotFrame, PointIndex> s_displayed = new(capacity: 4);
    private static readonly Messages s_messages = Messages.Of(typeof(Figure).Assembly);

    public bool Continuous => this is Path or Curve;
    public Seq<DataPoint> Data => Sampled.Match(Some: static held => held.Values.Data(held.Domain), None: () => Located.Map((at, index) => Datum(index, at)));

    public Option<Box> Distribution
        => this switch {
            Box box => Some(box),
            Points or Path => Box.Of(0f, Samples.Of(Located.Map(static at => at.Y))).ToOption(),
            Region or Bars or Field or Label or Curve or Grid => Recorded.Bind(static values => Box.Of(0f, values).ToOption()),
        };

    internal Seq<Marker> Art
        => this switch {
            Points points => points.Marker.ToSeq(),
            Path path => path.Start.ToSeq() + path.End.ToSeq(),
            Region or Bars or Box or Field or Label or Curve or Grid => [],
        };
    private Seq<Vector2> Located
        => this switch {
            Points points => points.At,
            Path path => path.Vertices,
            Box box => [new(box.At, box.Median)],
            Region or Bars or Field or Label or Curve or Grid => [],
        };
    private Option<(AxisRange Domain, Samples Values)> Sampled
        => this switch {
            Bars bars => (bars.Domain, bars.Values),
            Curve curve => (curve.Domain, curve.Samples),
            Region or Points or Box or Field or Label or Path or Grid => None,
        };
    public Option<(Samples Values, Option<Axis> Scale)> Colors
        => this switch {
            Points points => points.Values.Map(values => (values, points.Intensity)),
            Field grid => (grid.Values, grid.Intensity),
            Region or Bars or Box or Label or Path or Curve or Grid => None,
        };
    private Option<Samples> Recorded => this is Field grid ? Some(grid.Values) : Sampled.Map(static held => held.Values);

    public Figure Colored(Axis scale)
        => this switch {
            Points { Intensity.IsNone: true } points => points with { Intensity = scale },
            Field { Intensity.IsNone: true } field => field with { Intensity = scale },
            _ => this,
        };

    public static bool Placeable(Vector2 at) => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(at));
    public static bool Placeable(SKRect box)
        => Placeable(box.Location) && Placeable(new Vector2(box.Right, box.Bottom)) && Placeable(new Vector2(box.Width, box.Height));

    internal float[] Fractions()
        => Colors.Map(held => {
            float[] values = [.. held.Values.Items];
            if (held.Scale.IsNone && held.Values.Extent is var extent && float.IsPositiveInfinity(extent.High - extent.Low))
                values.AsSpan().Projected(extent, static (range, value) => (float)(((double)value - range.Low) / ((double)range.High - range.Low)));
            else
                held.Scale.IfNone(() => held.Values.Extent.Range.IfNone(AxisRange.Unit)).Fractions(values);
            return values;
        }).IfNone([]);

    internal static bool HasArea(SKRect box) => box is { Width: > 0f, Height: > 0f } && Placeable(box);

    private protected virtual Seq<DataPoint> Read(PlotPlane plane) => Data;

    private DataPoint Datum(int index, Vector2 at) => new(index, at) { Intensity = Colors.Bind(held => held.Values.At(index)).Filter(float.IsFinite) };

    private static bool Same(Seq<Vector2> one, Seq<Vector2> other) {
        ReadOnlySpan<Vector2> left = one.AsSpan();
        ReadOnlySpan<Vector2> right = other.AsSpan();
        return left == right || MemoryMarshal.AsBytes(left).SequenceEqual(MemoryMarshal.AsBytes(right));
    }

    // --- [SUMMARIES]

    public virtual DataExtent Extent(PhysicalAxis along) => DataExtent.Of([.. Located.Map(along.Of)]);

    public string Spoken(PlotPlane plane, DataPoint datum, QuantityFormat format)
        => format.Listed(Seq(plane.Spoken(datum.Value, format)) + datum.Intensity.Map(value =>
            Colors.Bind(static held => held.Scale).Map(scale => scale.Spoken(value, format)).IfNone(() => format.Write(Scale.Free.Notation, value))).ToSeq());

    public Seq<(DataPoint Datum, string Formatted)> Tabular(PlotPlane plane, QuantityFormat format)
        => Read(plane).Map(datum => (datum, Spoken(plane, datum, format))).Strict();

    public string Describe(string label, PlotPlane plane, QuantityFormat format) {
        int count = Recorded.Map(static values => values.FiniteCount).IfNone(() => this is Region ? 1 : Located.Count(Placeable));
        return format.Listed(Seq(label, s_messages.Write(format.Culture, "Chart.Points", ("count", count))).Filter(static part => !string.IsNullOrWhiteSpace(part))
            + plane.Dimensions.Choose(held => Extent(held.Along).Range.Map(range => s_messages.Write(format.Culture, "Extent.Between",
                ("low", held.Axis.Spoken(range.From, format)), ("high", held.Axis.Spoken(range.To, format))))));
    }

    // --- [INTERPOLATION]

    public Option<Figure> Toward(Figure to, float progress)
        => (this, to) switch {
            _ when float.IsNaN(progress) => None,
            (Path source, Path other) when source.Vertices.Count == other.Vertices.Count
                && source.Holes.Map(static hole => hole.Count) == other.Holes.Map(static hole => hole.Count) => other with {
                    Vertices = Lerped(source.Vertices, other.Vertices, progress),
                    Holes = source.Holes.Zip(other.Holes, (one, two) => Lerped(one, two, progress)),
                    Widths = Blended(source.Widths, other.Widths, progress),
                },
            (Region source, Region other) => other with { First = Blended(source.First, other.First, progress), Second = Blended(source.Second, other.Second, progress) },
            (Curve source, Curve other) =>
                from domain in source.Domain.Toward(other.Domain, progress)
                from samples in source.Samples.Toward(other.Samples, progress)
                select (Figure)(other with { Domain = domain, Samples = samples, Fill = Blended(source.Fill, other.Fill, progress) }),
            (Grid, Grid) => to,
            (Points source, Points other) when source.At.Count == other.At.Count => other with {
                At = Lerped(source.At, other.At, progress),
                Values = Blended(source.Values, other.Values, progress),
                Sizes = Blended(source.Sizes, other.Sizes, progress),
                Opacity = Blended(source.Opacity, other.Opacity, progress),
            },
            (Bars source, Bars other) =>
                from domain in source.Domain.Toward(other.Domain, progress)
                from values in source.Values.Toward(other.Values, progress)
                select (Figure)(other with { Domain = domain, Values = values, Floor = source.Floor.Toward(other.Floor, progress).IfNone(other.Floor) }),
            (Box source, Box other) => Box.Validated(float.Lerp(source.At, other.At, progress), float.Lerp(source.Minimum, other.Minimum, progress),
                float.Lerp(source.Lower, other.Lower, progress), float.Lerp(source.Median, other.Median, progress), float.Lerp(source.Upper, other.Upper, progress),
                float.Lerp(source.Maximum, other.Maximum, progress)).Map(Figure (box) => box with { Width = other.Width }).ToOption(),
            (Field source, Field other) when source.Columns == other.Columns && source.Rows == other.Rows
                => source.Values.Toward(other.Values, progress).Map(Figure (values) => new Field(other.Columns, other.Rows, values) { Intensity = other.Intensity }),
            (Label source, Label other) => source.Along.Toward(other.Along, progress).Map(Figure (along) => other with { Along = along }),
            _ => None,
        };

    public float Distance(Figure to)
        => (this, to) switch {
            (Path source, Path other) => source.Vertices.Cons(source.Holes).Zip(other.Vertices.Cons(other.Holes), Apart)
                .Fold(Apart(source.Widths, other.Widths), float.Hypot),
            (Region source, Region other) => float.Hypot(Apart(source.First, other.First), Apart(source.Second, other.Second)),
            (Curve source, Curve other) => float.Hypot(float.Hypot(source.Domain.Distance(other.Domain), source.Samples.Distance(other.Samples)), Apart(source.Fill, other.Fill)),
            (Points source, Points other) => float.Hypot(float.Hypot(Apart(source.At, other.At), Apart(source.Values, other.Values)),
                float.Hypot(Apart(source.Sizes, other.Sizes), Apart(source.Opacity, other.Opacity))),
            (Bars source, Bars other) => float.Hypot(float.Hypot(source.Domain.Distance(other.Domain), source.Values.Distance(other.Values)), source.Floor.Distance(other.Floor)),
            (Box source, Box other) => TensorPrimitives.Distance([source.At, source.Minimum, source.Lower, source.Median, source.Upper, source.Maximum],
                [other.At, other.Minimum, other.Lower, other.Median, other.Upper, other.Maximum]),
            (Field source, Field other) => source.Values.Distance(other.Values),
            (Label source, Label other) => source.Along.Distance(other.Along),
            _ => 0f,
        };

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) {
        Vector2[] blended = new Vector2[to.Count];
        TensorPrimitives.Lerp(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan()), progress,
            MemoryMarshal.Cast<Vector2, float>(blended.AsSpan()));
        return blended.ToSeqUnsafe();
    }

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T>
        => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Apart(Seq<Vector2> from, Seq<Vector2> to)
        => from.Count == to.Count && !from.IsEmpty
            ? TensorPrimitives.Distance(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan())) : 0f;

    private static float Apart<T>(Option<T> from, Option<T> to) where T : IInterpolated<T> => from.Bind(source => to.Map(source.Distance)).IfNone(0f);

    // --- [DRAWING]

    internal virtual void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);
    internal virtual void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) { }
    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;
    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static Seq<Vector2[]> Unbroken(Vector2[] fractions)
        => fractions.Length is 0 ? [] : TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Vector2, float>(fractions.AsSpan())) ? [fractions]
            : Samples.Runs(System.Array.ConvertAll(fractions, Placeable), 0, fractions.Length).Map(run => fractions[run.Start..run.End]);

    // --- [HITS]

    internal bool Hits(PlotFrame frame, SKPoint local, float reach, float halfStroke, float icon, Option<ResourceCache<HitShape, Outline>> outlines = default) {
        float radius = reach + halfStroke;
        return this switch {
            Grid => false,
            Points points => points.StampsHit(frame, local, reach, halfStroke, icon),
            Region region => frame.Contains(local, region.First, region.Second),
            Field => Nearest(frame, local).IsSome,
            Bars bars => new BarColumns(bars, frame).At(local).Choose(static bar => Region.Spanning(bar.Rect))
                .Exists(region => frame.Contains(local, region.First, region.Second)) || (radius > 0f && Traced()),
            Box or Path or Curve or Label => Traced(),
        };

        bool Traced() {
            (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
            return radius is >= 0f and < float.PositiveInfinity && (Contains(0f) || (radius > 0f && Contains(radius)));

            bool Contains(float width) => Outline.Covers(new HitPath(this, anchored, width), at, outlines);
        }
    }

    // --- [NAVIGATION]

    public Option<DataPoint> Nearest(
        PlotFrame frame, SKPoint local, Option<PhysicalAxis> along = default, float reach = float.PositiveInfinity, Option<Func<SKPoint, bool>> clip = default) {
        Option<PhysicalAxis> measured = along || Some(PhysicalAxis.Horizontal).Filter(_ => Sampled.IsSome);
        return Closest(frame, local, along, reach, value => {
            SKPoint at = frame.Point(value);
            return Placeable(at) && measured.Map(axis => float.Abs(axis.Of(at) - axis.Of(local))).IfNone(() => SKPoint.Distance(at, local)) <= reach
                && frame.Plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(value)))
                && clip.ForAll(shown => shown(at));
        });
    }

    private protected virtual Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
        => Sampled.Filter(_ => !along.Exists(static axis => axis == PhysicalAxis.Vertical)).Match(
            Some: held => frame.Valued(local).Filter(Placeable).Bind(at => held.Values.Nearest(held.Domain, at.X, frame.Plane.Ruler(PhysicalAxis.Horizontal),
                frame.Rectilinear ? float.BitIncrement(reach / float.Abs(frame.Matrix.ScaleX)) : float.PositiveInfinity, admitted)),
            None: () => {
                (PointIndex dots, SKPoint at) = Displayed(frame, local);
                return dots.Closest(at, along, reach, admitted);
            });

    private protected (PointIndex Index, SKPoint Local) Displayed(PlotFrame frame, SKPoint local) {
        (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
        return (s_displayed.GetOrAdd(this, anchored, static (held, figure) => {
            Seq<DataPoint> data = figure.Sampled.IsSome ? figure.Data.Strict() : [];
            Seq<Vector2> places = data.IsEmpty ? figure.Located : data.Map(static datum => datum.Value);
            return new PointIndex(held.Box, held.Points(places), data.IsEmpty ? index => figure.Datum(index, places[index]) : index => data[index]);
        }), at);
    }

    internal bool Walks(PhysicalAxis along) => this is Field || along == PhysicalAxis.Horizontal;

    internal virtual Option<DataPoint> Walked(PlotPlane plane, Bearing toward, Option<DataPoint> from) {
        Option<AxisRange> visible = plane.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain);
        return toward.Along != PhysicalAxis.Horizontal ? None : Sampled.Match(
            Some: sampled => {
                (int low, int high) = sampled.Values.Covered(sampled.Domain, visible);
                int sign = visible.Exists(window => MathF.Sign(window.Span) != MathF.Sign(sampled.Domain.Span)) ? -toward.Sign : toward.Sign;
                int start = Target(from.Map(static datum => datum.Index), Stride(int.Max(1, high - low)), sign, low, high);
                return sampled.Values.Settled(sampled.Domain, start, sign, low, high);
            },
            None: () => {
                Seq<DataPoint> data = visible.Map(window => toSeq(Data.Filter(datum => window.Contains(datum.Value.X))
                    .OrderBy(datum => MathF.Sign(window.Span) * datum.Value.X))).IfNone(() => Data).Strict();
                Option<int> current = from.Bind(held => toSeq(data.Index()).Find(entry => entry.Item.Index == held.Index).Map(static entry => entry.Index));
                return data.IsEmpty ? None : data.At(Target(current, Stride(data.Count), toward.Sign, 0, data.Count - 1));
            });

        Option<int> Stride(int count) => toward.Granularity.Distance(1f, count).Map(static distance => (int)distance);
    }

    private static int Target(Option<int> from, Option<int> by, int sign, int low, int high)
        => from.Bind(index => by.Map(stride => index + (long)sign * stride))
            .Map(next => (int)long.Clamp(next, low, int.Max(low, high))).IfNone(by.IsSome == (sign > 0) ? low : high);
}
