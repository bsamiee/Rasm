using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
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

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, DataPoint> Data) {
    public Option<Vector2> Position { get; init; }
    public Option<PlotChannel> Channel { get; init; }
}

public sealed record TabularDatum(int Index, Vector2 Value, Option<float> Intensity, string Formatted) {
    public Option<Key> Key { get; init; }
}

[Description("What bars stand on and what a filled curve reaches down to: one level, or a level for each value")]
public readonly union Floor(float, Samples) : IInterpolated<Floor> {
    internal DataExtent Extent
        => this switch {
            null => DataExtent.Empty,
            float level => DataExtent.Of(level),
            Samples levels => levels.Extent,
        };

    internal Option<float> At(int index)
        => this switch {
            null => None,
            float level => level,
            Samples levels => levels.At(index),
        };

    public Option<Floor> Toward(Floor to, float progress)
        => (this, to, progress) switch {
            (_, _, float.NaN) or (null, _, _) or (float, null or Samples, _) or (Samples, null or float, _) => None,
            (float from, float level, _) => Some<Floor>(float.Lerp(from, level, progress)),
            (Samples from, Samples levels, _) => from.Toward(levels, progress).Map(static Floor (blended) => blended),
        };

    public float Distance(Floor to)
        => (this, to) switch {
            (float from, float level) => MathF.Abs(level - from),
            (Samples from, Samples levels) => from.Distance(levels),
            (null, _) or (float, null or Samples) or (Samples, null or float) => 0f,
        };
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

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, First), frame.Plane.Spans(PhysicalAxis.Vertical, Second));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Contains(local, First, Second);
    }

    public sealed record Points(Seq<Vector2> At) : Figure {
        private static readonly ConditionalWeakTable<Points, PointIndex> s_dataPoints = [];

        public Option<Samples> Values { get; init; }
        public Option<Samples> Sizes { get; init; }
        public Option<Samples> Opacity { get; init; }
        public Option<Marker> Marker { get; init; }

        internal bool UsesSprites => Marker.IsSome || Sizes.IsSome || Values.IsSome || Opacity.IsSome;

        public override Seq<DataPoint> Data => At.Map(static (at, index) => new DataPoint(index, at));

        internal override Seq<Marker> Art => Marker.ToSeq();

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Interior(path, frame, pen);
            Dots(frame).Filter(static held => held.Size.IsNone).Iter(held => {
                path.MoveTo(held.At);
                path.LineTo(held.At);
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Dots(frame).Iter(held => held.Size.Iter(size => path.AddCircle(held.At.X, held.At.Y, size * pen.Icon / 2f)));

        public override DataExtent Extent(PhysicalAxis along) => DataExtent.Of([.. At.Map(along.Of)]);

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => StampsHit(frame, local, reach, halfStroke: 0f, icon: 1f);

        internal float Diameter(int index, float stroke, float icon)
            => Marker.Map(static marker => marker.Size).IfNone(() => Sizes.Bind(sizes => sizes.At(index)).Map(size => size * icon).IfNone(stroke));

        internal float OpacityAt(int index) => Opacity.Bind(samples => samples.At(index)).IfNone(1f);

        internal bool StampsHit(PlotFrame frame, SKPoint local, float reach, float halfStroke, float icon) {
            float widest = Marker.Map(static marker => marker.Size / 2f)
                .IfNone(() => Sizes.Map(sizes => float.MaxNumber(halfStroke, sizes.Extent.High * icon / 2f)).IfNone(halfStroke));
            return Placeable(local) && reach is >= 0f and < float.PositiveInfinity && widest is >= 0f and < float.PositiveInfinity
                && PointIndex.Displayed(At, frame, local) is (var dots, var at) && dots.Covers(at, reach + widest, (index, apart) => {
                    float radius = Diameter(index, 2f * halfStroke, icon) / 2f;
                    return radius is >= 0f and < float.PositiveInfinity && (!UsesSprites || radius > 0f) && OpacityAt(index) > 0f && apart <= reach + radius;
                });
        }

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => (along.IsNone && frame.IsIsotropicLinear
                ? from at in frame.Valued(local).Filter(Placeable)
                  from corners in frame.Valued([frame.Box.Location, new SKPoint(frame.Box.Right, frame.Box.Bottom)])
                  from index in s_dataPoints.GetValue(this, static points => new PointIndex(points.At.Map<SKPoint>(static point => point)))
                      .Closest(at, None, new SKRect(corners[0].X, corners[0].Y, corners[1].X, corners[1].Y), held => admitted(At[held]))
                  select index
                : PointIndex.Closest(At, frame, local, along, admitted)).Map(index => new DataPoint(index, At[index]));

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame)
            => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (At: at, Size: Sizes.Bind(sizes => sizes.At(index)))).Filter(static held => Placeable(held.At));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Floor Floor { get; init; } = 0f;
        public Fraction Width { get; init; } = Fraction.MaxValue;
        public Factor MinimumPixels { get; init; } = Factor.Unit;

        public Bars(Samples values) : this(values.Indexed, values) { }

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Values);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static bars => bars.Values.Spanned(bars.Domain, 0.5d), vertical: static bars => bars.Floor.Extent.Joined(bars.Values.Extent));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => new BarColumns(this, frame).Enclose(path, pen);

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => new BarColumns(this, frame).At(local).Choose(static bar => Region.Spanning(bar.Rect))
                .Exists(region => region.Hits(frame, local, reach)) || (reach > 0f && base.Hits(frame, local, reach));

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted) {
            BarColumns columns = new(this, frame);
            return columns.Single ? base.Closest(frame, local, along, reach, admitted)
                : columns.Closest(local, along.IfNone(PhysicalAxis.Horizontal), reach, admitted);
        }
    }

    public sealed record Box(float At, FiveNumberSummary Summary) : Figure {
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<DataPoint> Data => [new(0, new Vector2(At, Summary.Median))];

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static box => DataExtent.Of(box.At - (float)box.Width / 2f, box.At + (float)box.Width / 2f),
                vertical: static box => DataExtent.Of(box.Summary.Minimum, box.Summary.Maximum));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Interior(path, frame, pen);
            Seq<Seq<Vector2>>([new(At - half, Summary.Median), new(At + half, Summary.Median)],
                [new(At, Summary.Minimum), new(At, Summary.Lower)], [new(At, Summary.Upper), new(At, Summary.Maximum)])
                .Iter(whisker => new Path(whisker).Edges(path, frame, pen));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Region.Spanning(new SKRect(At - half, Summary.Lower, At + half, Summary.Upper)).Iter(body => body.Interior(path, frame, pen));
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
            => Fault.Unless(columns > 0 && rows > 0 && Math.BigMul(columns, rows) == values.Values.Length, SkiaReason.Range, (columns, rows, values.Values.Length))
                .Map(_ => new Field(columns, rows, values));

        public Option<float> Cell(int index) => Values.At(index).Filter(float.IsFinite);

        public override Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
            => toSeq(Enumerable.Range(0, Values.Values.Length)).Choose(index =>
                Reading(plane, index).Map(held => new TabularDatum(index, held.Value, Cell(index), Spoken(plane, held, format)))).Strict();

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, None), frame.Plane.Spans(PhysicalAxis.Vertical, None));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => Nearest(frame, local).IsSome;

        internal override bool Walks(PhysicalAxis along) => true;

        internal override Option<DataPoint> Walked(PlotPlane plane, Bearing toward, Option<DataPoint> from) {
            bool across = toward.Along == PhysicalAxis.Horizontal;
            int length = across ? Columns : Rows;
            int sign = across ? toward.Sign : -toward.Sign;
            Option<int> stride = toward.Granularity.Distance(1f, length).Map(static distance => (int)distance);
            int x = from.Map(datum => datum.Index % Columns).IfNone(Columns / 2);
            int y = from.Map(datum => datum.Index / Columns).IfNone(Rows / 2);
            int offset = Target(from.Map(_ => across ? x : y), stride, sign, 0, length - 1);
            int direction = stride.IsSome ? sign : -sign;
            int reach = direction > 0 ? length - offset : offset + 1;
            return toSeq(Range(0, reach)).Choose(step => {
                int next = offset + direction * step;
                int column = across ? next : x;
                int row = across ? y : next;
                int index = row * Columns + column;
                return Reading(plane, index);
            }).Head || from;
        }

        public override string Spoken(PlotPlane plane, DataPoint datum, QuantityFormat format)
            => format.Listed(Seq(plane.Spoken(datum.Value, format))
                + Cell(datum.Index).Map(value => Intensity.Map(axis => axis.Spoken(value, format)).IfNone(() => format.Write(Scale.Free.Notation, value))).ToSeq());

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => frame.Valued(local).Filter(at => frame.Plane.Contains(PhysicalAxis.Horizontal, None, at.X) && frame.Plane.Contains(PhysicalAxis.Vertical, None, at.Y)).Bind(at => {
                int column = GridIndex(frame.Plane.Fraction(PhysicalAxis.Horizontal, at.X), Columns);
                int row = GridIndex(frame.Plane.Fraction(PhysicalAxis.Vertical, at.Y), Rows);
                return Reading(frame.Plane, row * Columns + column);
            });

        private Option<DataPoint> Reading(PlotPlane plane, int index)
            => Cell(index).Map(_ => new DataPoint(index, new Vector2(plane.Value(PhysicalAxis.Horizontal, (index % Columns + 0.5f) / Columns),
                plane.Value(PhysicalAxis.Vertical, (index / Columns + 0.5f) / Rows))));

        private static int GridIndex(float share, int count) => int.Clamp(int.CreateSaturating(float.Floor(share * count)), 0, count - 1);

        internal float[] Fractions() {
            float[] values = [.. Values.Items];
            _ = (Intensity || Values.Extent.Range.Map<Axis>(static range => range)).IfNone(AxisRange.Unit).Fractions(values);
            return values;
        }
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }

        public override DataExtent Extent(PhysicalAxis along) => Along.Extent(along);
    }

    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        [Description("Whether its edges run straight on the screen, in place of straight along the axes")]
        public bool Straight { get; init; }
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        [Description("The outlines of a geometry, with the holes of each")]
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

        public override Seq<DataPoint> Data => Vertices.Map(static (at, index) => new DataPoint(index, at));

        internal override Seq<Marker> Art => Start.ToSeq() + End.ToSeq();

        public override DataExtent Extent(PhysicalAxis along) => DataExtent.Of([.. Vertices.Map(along.Of)]);

        private protected override Option<DataPoint> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => PointIndex.Closest(Vertices, frame, local, along, admitted).Map(index => new DataPoint(index, Vertices[index]));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                Vector2[] placed = !Straight && frame.Plane is PlotPlane.Polar ? frame.Plane.Fractions([.. loop]) : frame.Plane.Wrapped(loop);
                SKPoint[] Segment(Vector2 from, Vector2 to) {
                    (SKPoint start, SKPoint end) = pen.Snapped(frame.Projected(from), frame.Projected(to));
                    return [start, end];
                }

                Seq<Vector2[]> lines = closed ? placed switch {
                    [var first, _, .., var last] when first == last => [placed[..^1]],
                    _ => [placed],
                } : Unbroken(placed);
                lines.Iter(line =>
                    Interpolation.Edges(path, (Interpolation == Interpolation.Linear && !Straight, line) switch {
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
        public Option<Floor> Fill { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;

        public Curve(Samples samples) : this(samples.Indexed, samples) { }

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Samples);

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static curve => curve.Samples.Spanned(curve.Domain, 0d),
                vertical: static curve => curve.Fill.Map(static floor => floor.Extent).IfNone(DataExtent.Empty).Joined(curve.Samples.Extent));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Trace(path, frame, pen, None);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Fill.Iter(floor => Trace(path, frame, pen, floor));

        private void Trace(SKPathBuilder path, PlotFrame frame, Pen pen, Option<Floor> fill) {
            Option<Axis> vertical = frame.Plane.Dimension(PhysicalAxis.Vertical);
            Samples upper = Samples.On(vertical);
            (int first, int last) = upper.Visible(frame.Plane, Domain);
            float columns = float.Max(1f, frame.Pixels(PhysicalAxis.Horizontal, pen.Device));
            Interpolation shape = Step.IsNone && last - first <= columns ? Interpolation : Interpolation.Linear;
            Option<Samples> lower = fill.Bind(floor => floor is Samples paired ? Some(paired.On(vertical)) : None);
            Seq<(int Start, int End)> runs = lower.Fold(upper.Runs((first, last)), static (held, samples) => held.Bind(samples.Runs));
            Seq<Vector2[]> tops = Lines(upper);
            fill.Match(
                Some: floor => tops.Zip(floor switch {
                    float at => Axis.Bounded(frame.Plane.Fraction(PhysicalAxis.Vertical, at)) is var level && float.IsFinite(level)
                        ? tops.Map(line => (Vector2[])[line[0] with { Y = level }, line[^1] with { Y = level }]) : [],
                    null or Samples _ => lower.Map(Lines).IfNone([]),
                }).Iter(pair => {
                    Follow(pair.First, shape, reversed: false);
                    Follow(pair.Second, lower.IsSome ? shape : Interpolation.Linear, reversed: true);
                    path.Close();
                }),
                None: () => tops.Iter(line => Follow(line, shape, reversed: false)));

            Seq<Vector2[]> Lines(Samples samples)
                => samples.Decimated(frame.Plane, Domain, columns, runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. line.Window(2, pair => Stair(pair[0], pair[1], float.Lerp(pair[0].X, pair[1].X, (float)step))).SelectMany(static stair => stair),
                    line[^1],
                ]).IfNone(line)).Strict();

            static Vector2[] Stair(Vector2 start, Vector2 end, float jump) => [start, start with { X = jump }, end with { X = jump }];

            void Follow(Vector2[] line, Interpolation along, bool reversed)
                => along.Edges(path, along == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line),
                    _ => System.Array.ConvertAll(line, at => Math.Abs((double)at.X - line[0].X)), closed: false, reversed: reversed);
        }
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        private static readonly ConditionalWeakTable<Graph, Samples> s_probes = [];

        internal Samples Probed => s_probes.GetValue(this, static graph => new Samples(Generate.LinearSpacedMap(256, 0d, 1d, graph.Probe)));

        public override Seq<DataPoint> Data => Probed.Data(Domain);

        internal float Probe(double fraction) => Function((float)double.Lerp(Domain.From, Domain.To, fraction));

        public override DataExtent Extent(PhysicalAxis along)
            => along.Switch(this, horizontal: static graph => DataExtent.Of(graph.Domain.From, graph.Domain.To), vertical: static graph => graph.Probed.Extent);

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

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => false;

        internal override float Weight(PlotFrame frame, Pen pen)
            => !Major && (Spacing.IsSome || (Ticks.IsNone && Positions.IsNone)) && Spacing.IfNone(pen.Spacing) is > 0f and var spacing
                ? float.Clamp(Placed(frame, pen).Map(static tick => tick.Share).Distinct().Order().Window(2, static pair => pair[1] - pair[0])
                    .Select(gap => gap * frame.Pixels(Along) / spacing - 1f).DefaultIfEmpty(1f).Min(), 0f, 1f)
                : 1f;

        private Seq<(float Share, bool Major)> Placed(PlotFrame frame, Pen pen)
            => Positions.IfNone(() => frame.Plane.Dimension(Along)
                .Map(axis => axis.Placed(Ticks, Spacing.IfNone(pen.Spacing) / frame.Pixels(Along)).Map(static tick => (tick.Share, tick.Major))).IfNone([]));
    }

    private sealed class PointIndex(Seq<SKPoint> points) {
        private static readonly FastConcurrentLru<(Seq<Vector2> Values, PlotFrame Frame), PointIndex> s_displayed = new(capacity: 256);

        private readonly Func<Option<PhysicalAxis>, SpatialIndex<(SKPoint At, int Index)>> _projected = memo((Option<PhysicalAxis> along) => {
            Seq<(SKPoint At, int Index)> finite = points.Map(static (at, index) => (At: at, Index: index)).Filter(static point => Figure.Placeable(point.At))
                .Map(point => (At: Project(point.At, along), point.Index));
            return SpatialIndex.Of(along.Fold(finite, static (held, axis) => toSeq(held.OrderByDescending(point => axis.Of(point.At))))
                .Map(static point => (SKRect.Create(point.At, SKSize.Empty), point)));
        });

        internal static (PointIndex Index, SKPoint Local) Displayed(Seq<Vector2> values, PlotFrame frame, SKPoint local) {
            (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
            return (s_displayed.GetOrAdd((values, anchored), static key => new PointIndex(key.Frame.Points(key.Values))), at);
        }

        internal static Option<int> Closest(Seq<Vector2> values, PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, Func<Vector2, bool> admitted) {
            (PointIndex index, SKPoint at) = Displayed(values, frame, local);
            return index.Closest(at, along, SKRect.Inflate(SKRect.Create(frame.Box.Location + (at - local), frame.Box.Size), 1f, 1f), held => admitted(values[held]));
        }

        internal Option<int> Closest(SKPoint local, Option<PhysicalAxis> along, SKRect window, Func<int, bool> admitted) {
            (SKPoint origin, SKPoint low, SKPoint high) = (Project(local, along), Project(window.Location, along), Project(new SKPoint(window.Right, window.Bottom), along));
            SpatialIndex<(SKPoint At, int Index)> index = _projected(along);
            return index.Nearest(origin).Bind(point => index.Query(point.At).Map(static held => held.Index).Find(admitted))
                || toSeq(index.Query(new SKRect(low.X, low.Y, high.X, high.Y)).OrderBy(point => Distance(point.At, origin)).ThenBy(static point => point.Index))
                    .Map(static point => point.Index).Find(admitted);
        }

        internal bool Covers(SKPoint local, float radius, Func<int, float, bool> hit)
            => _projected(None).Query(SKRect.Inflate(SKRect.Create(local, SKSize.Empty), radius, radius)).Exists(point => hit(point.Index, Distance(point.At, local)));

        private static float Distance(SKPoint from, SKPoint to) => (float)double.Hypot((double)to.X - from.X, (double)to.Y - from.Y);

        private static SKPoint Project(SKPoint at, Option<PhysicalAxis> along)
            => along.Fold((Vector2)at, static (point, axis) => axis.With(Vector2.Zero, axis.Of(point)));
    }

    private sealed class BarColumns(Bars bars, PlotFrame frame) {
        private readonly (int First, int Count, int Stride) _drawn = Drawn(bars, frame);

        internal bool Single => _drawn.Stride is 1;

        private static (int First, int Count, int Stride) Drawn(Bars bars, PlotFrame frame) {
            (int start, int end) = bars.Values.Visible(frame.Plane, bars.Domain);
            int stride = (bars.Floor, frame.Pixels(PhysicalAxis.Horizontal) / (float)bars.MinimumPixels) switch {
                (float, > 0f and < float.PositiveInfinity and var columns) when frame.Plane.Separable
                    => int.Clamp(int.CreateSaturating(float.Ceiling((end - start) / columns)), 1, int.Max(1, end - start)),
                (null or float or Samples, _) => 1,
            };
            int first = start / stride;
            return (first, start == end ? 0 : (end - 1) / stride - first + 1, stride);
        }

        private Seq<(SKRect Rect, DataPoint Datum)> From(int index) {
            int count = int.Min(_drawn.Stride, bars.Values.Items.Length - index);
            float half = (float)(count * (double)(float)bars.Width * frame.Plane.Bandwidth * double.Abs(bars.Values.Spacing(bars.Domain)) / 2d);
            float center = float.Lerp(bars.Values.Across(bars.Domain, index), bars.Values.Across(bars.Domain, index + count - 1), 0.5f);
            return from floor in bars.Floor.At(index).Filter(float.IsFinite).ToSeq()
                   from side in Seq(-1, 1)
                   from peak in bars.Values.PeakAt(index, index + count, minimum: side < 0).ToSeq()
                   let bar = new SKRect(center - half, floor, center + half, peak.Value)
                   where bar.Width is > 0f and < float.PositiveInfinity && float.IsFinite(bar.Height) && MathF.Sign(bar.Height) == side
                   select (bar, new DataPoint(peak.Index, new Vector2(bars.Values.Across(bars.Domain, peak.Index), peak.Value)));
        }

        internal void Enclose(SKPathBuilder path, Pen pen) {
            PlotPlane plane = frame.Plane;
            (Axis across, Axis up) = (plane.Ruler(PhysicalAxis.Horizontal), plane.Ruler(PhysicalAxis.Vertical));
            Vector2[] corners = plane.Fractions([.. toSeq(Enumerable.Range(_drawn.First, _drawn.Count)).Bind(column => From(column * _drawn.Stride))
                .Bind(static bar => Seq((Vector2)bar.Rect.Location, new Vector2(bar.Rect.Right, bar.Rect.Bottom)))]);
            toSeq(Enumerable.Range(0, corners.Length / 2)).Iter(index => {
                (Vector2 low, Vector2 high) = (corners[2 * index], corners[2 * index + 1]);
                plane.Enclose(path, frame, pen, across.Covered(low.X, high.X), up.Covered(low.Y, high.Y));
            });
        }

        internal Seq<(SKRect Rect, DataPoint Datum)> At(SKPoint local)
            => frame.Valued(local).Filter(Placeable).Map(at => (at.Y, Column: bars.Values.IndexAt(bars.Domain, at.X) / _drawn.Stride))
                .Filter(held => held.Column >= _drawn.First && held.Column - _drawn.First < _drawn.Count)
                .Map(held => toSeq(From(held.Column * _drawn.Stride).OrderBy(bar =>
                    float.Abs(held.Y - float.Clamp(held.Y, float.Min(bar.Rect.Top, bar.Rect.Bottom), float.Max(bar.Rect.Top, bar.Rect.Bottom)))))).IfNone([]);

        internal Option<DataPoint> Closest(SKPoint local, PhysicalAxis along, float reach, Func<Vector2, bool> admitted) {
            int last = _drawn.First + _drawn.Count;
            Option<(int Start, int End)> reached = along == PhysicalAxis.Horizontal && float.IsFinite(reach) && frame.Rectilinear
                ? frame.Valued([new SKPoint(local.X - reach, local.Y), new SKPoint(local.X + reach, local.Y)])
                    .Filter(static points => points.ForAll(Placeable)).Map(points => {
                        int left = bars.Values.IndexAt(bars.Domain, points[0].X) / _drawn.Stride;
                        int right = bars.Values.IndexAt(bars.Domain, points[1].X) / _drawn.Stride;
                        return (int.Max(_drawn.First, int.Min(left, right)), int.Min(last, int.Max(left, right) + 1));
                    })
                : None;
            (int start, int end) = reached.IfNone((_drawn.First, last));
            return (along == PhysicalAxis.Horizontal ? At(local).Map(static bar => bar.Datum).Find(datum => admitted(datum.Value)) : None)
                || toSeq(from column in Enumerable.Range(start, int.Max(0, end - start))
                         from bar in From(column * _drawn.Stride)
                         where admitted(bar.Datum.Value)
                         let point = frame.Point(bar.Datum.Value)
                         orderby float.Abs(along.Of(local) - along.Of(point)), float.Abs(along.Cross.Of(local) - along.Cross.Of(point))
                         select bar.Datum).Head;
        }
    }

    private static readonly IScopedCache<(Figure Figure, PlotFrame Frame, float Radius), SKPath> s_hits =
        new ConcurrentLruBuilder<(Figure Figure, PlotFrame Frame, float Radius), SKPath>().WithCapacity(256).AsScopedCache().WithAtomicGetOrAdd().Build();
    private static readonly Messages s_messages = Messages.Of(typeof(Figure).Assembly);

    public bool Continuous
        => this switch {
            Path or Curve or Graph => true,
            Region or Grid or Points or Bars or Box or Field or Label => false,
        };

    public virtual Seq<DataPoint> Data => Sampled.Map(static held => held.Values.Data(held.Domain)).IfNone([]);

    internal virtual Seq<Marker> Art => [];

    private protected virtual Option<(AxisRange Domain, Samples Values)> Sampled => None;

    private Option<Samples> Recorded => Sampled.Map(static held => held.Values) || (this switch {
        Field grid => Some(grid.Values),
        Graph graph => Some(graph.Probed),
        Path or Curve or Bars or Points or Box or Region or Grid or Label => None,
    });

    public static bool Placeable(Vector2 at) => Vector2.AllWhereAllBitsSet(Vector2.IsFinite(at));

    // --- [SUMMARIES]

    public virtual DataExtent Extent(PhysicalAxis along) => DataExtent.Empty;

    public virtual string Spoken(PlotPlane plane, DataPoint datum, QuantityFormat format) => plane.Spoken(datum.Value, format);

    public virtual Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
        => Data.Map(datum => new TabularDatum(datum.Index, datum.Value, None, Spoken(plane, datum, format))).Strict();

    public Option<FiveNumberSummary> Distribution
        => Recorded.Bind(static values => FiveNumberSummary.Of(values).ToOption()) || (this switch {
            Points or Path => FiveNumberSummary.Of(Samples.Owned([.. Data.Map(static datum => datum.Value.Y)])).ToOption(),
            Box box => Some(box.Summary),
            Curve or Graph or Bars or Field or Region or Grid or Label => None,
        });

    public (int Count, Option<AxisRange> XRange, Option<AxisRange> YRange, string Description) Describe(string label, PlotPlane plane, QuantityFormat format) {
        Option<AxisRange> xRange = Extent(PhysicalAxis.Horizontal).Range;
        Option<AxisRange> yRange = Extent(PhysicalAxis.Vertical).Range;
        int count = Recorded.Map(static values => values.FiniteCount).IfNone(() => this is Region ? 1 : Data.Count(static datum => Placeable(datum.Value)));
        Seq<string> ranges = plane.Dimensions.Choose(held => held.Along.Map(horizontal: xRange, vertical: yRange)
            .Map(range => s_messages.Write(format.Culture, "Extent.Between", ("low", held.Axis.Spoken(range.From, format)), ("high", held.Axis.Spoken(range.To, format)))));
        Seq<string> parts = Seq(label, s_messages.Write(format.Culture, "Chart.Points", ("count", count))).Filter(static part => !string.IsNullOrWhiteSpace(part)) + ranges;
        return (count, xRange, yRange, format.Listed(parts));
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
            (Graph source, Graph other) => source.Domain.Toward(other.Domain, progress).Map(Figure (domain) => other with {
                Domain = domain,
                Function = at => {
                    double fraction = ((double)at - domain.From) / ((double)domain.To - domain.From);
                    return float.Lerp(source.Probe(fraction), other.Probe(fraction), progress);
                },
            }),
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
            (Box source, Box other) => source.Summary.Toward(other.Summary, progress)
                .Map(Figure (summary) => other with { At = float.Lerp(source.At, other.At, progress), Summary = summary }),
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
            (Graph source, Graph other) => float.Hypot(source.Domain.Distance(other.Domain), source.Probed.Distance(other.Probed)),
            (Points source, Points other) => float.Hypot(float.Hypot(Apart(source.At, other.At), Apart(source.Values, other.Values)),
                float.Hypot(Apart(source.Sizes, other.Sizes), Apart(source.Opacity, other.Opacity))),
            (Bars source, Bars other) => float.Hypot(float.Hypot(source.Domain.Distance(other.Domain), source.Values.Distance(other.Values)), source.Floor.Distance(other.Floor)),
            (Box source, Box other) => float.Hypot(other.At - source.At, source.Summary.Distance(other.Summary)),
            (Field source, Field other) => source.Values.Distance(other.Values),
            (Label source, Label other) => source.Along.Distance(other.Along),
            _ => 0f,
        };

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) {
        Vector2[] blended = new Vector2[to.Count];
        TensorPrimitives.Lerp(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan()), progress,
            MemoryMarshal.Cast<Vector2, float>(blended.AsSpan()));
        return toSeq(blended);
    }

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T>
        => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Apart(Seq<Vector2> from, Seq<Vector2> to)
        => from.Count == to.Count && !from.IsEmpty
            ? TensorPrimitives.Distance(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan())) : 0f;

    private static float Apart<T>(Option<T> from, Option<T> to) where T : IInterpolated<T> => from.Bind(source => to.Map(source.Distance)).IfNone(0f);

    // --- [DRAWING]

    internal virtual void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;

    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static Seq<Vector2[]> Unbroken(Vector2[] fractions) => Samples.Runs(System.Array.ConvertAll(fractions, Placeable), 0, fractions.Length).Map(run => fractions[run.Start..run.End]);

    // --- [HITS]

    internal virtual bool Hits(PlotFrame frame, SKPoint local, float reach)
        => Placeable(local) && reach is >= 0f and < float.PositiveInfinity
            && (Contains(frame, local, 0f) || (reach > 0f && Contains(frame, local, reach)));

    internal bool Hits(PlotFrame frame, SKPoint local, float reach, float halfStroke, float icon)
        => this is Points points ? points.StampsHit(frame, local, reach, halfStroke, icon) : Hits(frame, local, reach + halfStroke);

    private bool Contains(PlotFrame frame, SKPoint local, float radius) {
        (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
        using Lifetime<SKPath> geometry = s_hits.ScopedGetOrAdd((this, anchored, radius), static key => new Scoped<SKPath>(key.Radius switch {
            0f => Outline.Built(path => key.Figure.Interior(path, key.Frame, Pen.Hit)),
            _ => Outline.Built(path => {
                using SKPath edges = Outline.Built(builder => key.Figure.Edges(builder, key.Frame, Pen.Hit));
                using SKPaint stroke = new() { Style = SKPaintStyle.Stroke, StrokeWidth = key.Radius * 2f, StrokeCap = SKStrokeCap.Round, StrokeJoin = SKStrokeJoin.Round };
                _ = stroke.GetFillPath(edges, path);
            }),
        }));
        return geometry.Value.Contains(at.X, at.Y);
    }

    // --- [NAVIGATION]

    public Option<DataPoint> Nearest(
        PlotFrame frame, SKPoint local, Option<PhysicalAxis> along = default, float reach = float.PositiveInfinity, Option<Func<SKPoint, bool>> clip = default) {
        Option<PhysicalAxis> measured = along || Some(PhysicalAxis.Horizontal).Filter(_ => Sampled.IsSome || this is Graph);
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
                Seq<DataPoint> data = Data.Strict();
                return PointIndex.Closest(data.Map(static datum => datum.Value), frame, local, along, admitted).Map(index => data[index]);
            });

    internal virtual bool Walks(PhysicalAxis along) => along == PhysicalAxis.Horizontal;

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
