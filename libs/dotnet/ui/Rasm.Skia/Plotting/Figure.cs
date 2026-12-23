using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Marker(Icon Icon, float Size);

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, (int Index, Vector2 Value)> Data) {
    public Option<Vector2> Position { get; init; }
    public Option<PlotChannel> Channel { get; init; }
}

public sealed record TabularDatum(int Index, Vector2 Value, Option<float> Intensity, string Formatted) {
    public Option<Key> Key { get; init; }
}

public sealed record SeriesSummary(string Label, int Count, Option<AxisRange> XRange, Option<AxisRange> YRange, Option<Summary> Distribution, string Description);

public closed record Floor : IInterpolated<Floor> {
    public sealed record Baseline(float Value) : Floor;

    public sealed record Lower(Samples Samples) : Floor;

    internal Reach Reach
        => this switch {
            Baseline { Value: var value } => Reach.Of(value),
            Lower { Samples: var samples } => samples.Reach,
        };

    internal Option<float> At(int index)
        => this switch {
            Baseline { Value: var value } => value,
            Lower { Samples: var samples } => samples.At(index),
        };

    public Option<Floor> Toward(Floor to, float progress)
        => (this, to, progress) switch {
            (_, _, float.NaN) or (Baseline, Lower, _) or (Lower, Baseline, _) => None,
            (Baseline source, Baseline other, _) => new Baseline(float.Lerp(source.Value, other.Value, progress)),
            (Lower source, Lower other, _) => source.Samples.Toward(other.Samples, progress).Map(static Floor (samples) => new Lower(samples)),
        };

    public float Distance(Floor to)
        => (this, to) switch {
            (Baseline source, Baseline other) => MathF.Abs(other.Value - source.Value),
            (Lower source, Lower other) => source.Samples.Distance(other.Samples),
            (Baseline, Lower) or (Lower, Baseline) => 0f,
        };
}

public closed partial record Figure : IInterpolated<Figure> {
    public sealed record Region : Figure {
        public Option<AxisRange> First { get; init; }
        public Option<AxisRange> Second { get; init; }

        public static Option<Region> Spanning(float left, float right, float low, float high)
            => (AxisRange.Validated(left, right), AxisRange.Validated(low, high))
                .Apply(static (across, up) => new Region { First = across, Second = up }).As().ToOption();

        internal override Reach Reached(PhysicalAxis along) => along.Map(horizontal: First, vertical: Second).Map(static range => Reach.Of(range.From, range.To)).IfNone(Reach.Empty);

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

        public override Seq<(int Index, Vector2 Value)> Data => At.Map(static (at, index) => (Index: index, Value: at));

        internal override Seq<Marker> Art => Marker.ToSeq();

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Interior(path, frame, pen);
            Dots(frame).Filter(static held => held.Size.IsNone).Iter(held => {
                path.MoveTo(held.At);
                path.LineTo(held.At);
            });
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Dots(frame).Iter(held => held.Size.Iter(size => path.AddCircle(held.At.X, held.At.Y, size * pen.Icon / 2f)));

        internal override Reach Reached(PhysicalAxis along) => Reach.Of([.. At.Map(along.Of)]);

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => StampsHit(frame, local, reach, halfStroke: 0f, icon: 1f);

        internal float Diameter(int index, float stroke, float icon)
            => Marker.Map(static marker => marker.Size).IfNone(() => Sizes.Bind(sizes => sizes.At(index)).Map(size => size * icon).IfNone(stroke));

        internal float OpacityAt(int index) => Opacity.Bind(samples => samples.At(index)).IfNone(1f);

        internal bool StampsHit(PlotFrame frame, SKPoint local, float reach, float halfStroke, float icon) {
            float widest = Marker.Map(static marker => marker.Size / 2f)
                .IfNone(() => Sizes.Map(sizes => float.MaxNumber(halfStroke, sizes.Reach.High * icon / 2f)).IfNone(halfStroke));
            return Placeable(local) && reach is >= 0f and < float.PositiveInfinity && widest is >= 0f and < float.PositiveInfinity
                && Displayed(At, frame, local) is (var dots, var at) && dots.Covers(at, reach + widest, (index, apart) => {
                    float radius = Diameter(index, 2f * halfStroke, icon) / 2f;
                    return radius is >= 0f and < float.PositiveInfinity && (!UsesSprites || radius > 0f) && OpacityAt(index) > 0f && apart <= reach + radius;
                });
        }

        private protected override Option<(int Index, Vector2 Value)> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => (along.IsNone && frame.IsIsotropicLinear
                ? from at in frame.Valued(local).Filter(Placeable)
                  from corners in frame.Valued([frame.Box.Location, new SKPoint(frame.Box.Right, frame.Box.Bottom)])
                  from index in s_dataPoints.GetValue(this, static points => new PointIndex(points.At.Map<SKPoint>(static point => point)))
                      .Closest(at, None, new SKRect(corners[0].X, corners[0].Y, corners[1].X, corners[1].Y), held => admitted(At[held]))
                  select index
                : ClosestDisplayed(At, frame, local, along, admitted)).Map(index => (index, Value: At[index]));

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame)
            => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (At: at, Size: Sizes.Bind(sizes => sizes.At(index)))).Filter(static held => Placeable(held.At));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Floor Floor { get; init; } = new Floor.Baseline(0f);
        public Fraction Width { get; init; } = Fraction.MaxValue;
        public Factor MinimumPixels { get; init; } = Factor.Unit;

        public Bars(Samples values) : this(values.Indexed, values) { }

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Values);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static bars => bars.Values.Spanned(bars.Domain, 0.5d), vertical: static bars => bars.Floor.Reach.Joined(bars.Values.Reach));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            PlotPlane plane = frame.Plane;
            (Axis across, Axis up) = (plane.Ruler(PhysicalAxis.Horizontal), plane.Ruler(PhysicalAxis.Vertical));
            (int first, int count, int stride) = Columns(frame);
            Vector2[] corners = plane.Fractions([.. toSeq(Enumerable.Range(first, count)).Bind(slot => Column(plane, slot * stride, stride))
                .Bind(static bar => Seq((Vector2)bar.Rect.Location, new Vector2(bar.Rect.Right, bar.Rect.Bottom)))]);
            toSeq(Enumerable.Range(0, corners.Length / 2)).Iter(index => {
                (Vector2 low, Vector2 high) = (corners[2 * index], corners[2 * index + 1]);
                plane.Enclose(path, frame, pen, across.Covered(low.X, high.X), up.Covered(low.Y, high.Y));
            });
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => ColumnAt(frame, local).Choose(static bar => Region.Spanning(bar.Rect.Left, bar.Rect.Right, bar.Rect.Top, bar.Rect.Bottom))
                .Exists(region => region.Hits(frame, local, reach)) || (reach > 0f && base.Hits(frame, local, reach));

        private protected override Option<(int Index, Vector2 Value)> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted) {
            (int first, int count, int stride) = Columns(frame);
            return stride is 1 ? base.Closest(frame, local, along, reach, admitted) : Dense();

            Option<(int Index, Vector2 Value)> Dense() {
                PhysicalAxis axis = along.IfNone(PhysicalAxis.Horizontal);
                Option<(int Start, int End)> limits = axis == PhysicalAxis.Horizontal && float.IsFinite(reach)
                    && frame.Matrix is { SkewX: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f }
                        ? frame.Valued([new SKPoint(local.X - reach, local.Y), new SKPoint(local.X + reach, local.Y)])
                            .Filter(static points => points.ForAll(Placeable)).Map(points => {
                                int left = Values.IndexAt(Domain, points[0].X) / stride;
                                int right = Values.IndexAt(Domain, points[1].X) / stride;
                                return (int.Max(first, int.Min(left, right)), int.Min(first + count, int.Max(left, right) + 1));
                            })
                        : None;
                (int start, int end) = limits.IfNone((first, first + count));
                return (axis == PhysicalAxis.Horizontal ? ColumnAt(frame, local).Map(static bar => bar.Datum).Find(datum => admitted(datum.Value)) : None)
                    || toSeq(from column in Enumerable.Range(start, int.Max(0, end - start))
                             from bar in Column(frame.Plane, column * stride, stride)
                             where admitted(bar.Datum.Value)
                             let point = frame.Point(bar.Datum.Value)
                             orderby float.Abs(axis.Of(local) - axis.Of(point)), float.Abs(axis.Cross.Of(local) - axis.Cross.Of(point))
                             select bar.Datum).Head;
            }
        }

        private (int First, int Count, int Stride) Columns(PlotFrame frame) {
            (int start, int end) = Values.Visible(frame.Plane, Domain);
            int stride = (Floor, frame.Pixels(PhysicalAxis.Horizontal) / (float)MinimumPixels) switch {
                (Floor.Baseline, > 0f and < float.PositiveInfinity and var columns) when frame.Plane.Separable
                    => int.Clamp(int.CreateSaturating(float.Ceiling((end - start) / columns)), 1, int.Max(1, end - start)),
                (Floor.Baseline or Floor.Lower, _) => 1,
            };
            int first = start / stride;
            return (first, start == end ? 0 : (end - 1) / stride - first + 1, stride);
        }

        private Seq<(SKRect Rect, (int Index, Vector2 Value) Datum)> ColumnAt(PlotFrame frame, SKPoint local) {
            (int first, int count, int stride) = Columns(frame);
            return frame.Valued(local).Filter(Placeable).Map(at => (at.Y, Group: Values.IndexAt(Domain, at.X) / stride))
                .Filter(held => held.Group >= first && held.Group - first < count)
                .Map(held => toSeq(Column(frame.Plane, held.Group * stride, stride).OrderBy(bar =>
                    float.Abs(held.Y - float.Clamp(held.Y, float.Min(bar.Rect.Top, bar.Rect.Bottom), float.Max(bar.Rect.Top, bar.Rect.Bottom)))))).IfNone([]);
        }

        private Seq<(SKRect Rect, (int Index, Vector2 Value) Datum)> Column(PlotPlane plane, int index, int stride) {
            int count = int.Min(stride, Values.Items.Length - index);
            float half = (float)(count * (double)(float)Width * plane.Bandwidth * double.Abs(Values.Slot(Domain)) / 2d);
            float center = float.Lerp(Values.Across(Domain, index), Values.Across(Domain, index + count - 1), 0.5f);
            return from floor in Floor.At(index).Filter(float.IsFinite).ToSeq()
                   from side in Seq(-1, 1)
                   from peak in Values.PeakAt(index, index + count, minimum: side < 0).ToSeq()
                   let bar = new SKRect(center - half, floor, center + half, peak.Value)
                   where bar.Width is > 0f and < float.PositiveInfinity && float.IsFinite(bar.Height) && MathF.Sign(bar.Height) == side
                   select (bar, (peak.Index, new Vector2(Values.Across(Domain, peak.Index), peak.Value)));
        }
    }

    public sealed record Box(float At, Summary Summary) : Figure {
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<(int Index, Vector2 Value)> Data => [(0, new Vector2(At, Summary.Median))];

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static box => Reach.Of(box.At - (float)box.Width / 2f, box.At + (float)box.Width / 2f),
                vertical: static box => Reach.Of(box.Summary.Minimum, box.Summary.Maximum));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Interior(path, frame, pen);
            Seq<Seq<Vector2>>([new(At - half, Summary.Median), new(At + half, Summary.Median)],
                [new(At, Summary.Minimum), new(At, Summary.Lower)], [new(At, Summary.Upper), new(At, Summary.Maximum)])
                .Iter(whisker => new Path(whisker).Edges(path, frame, pen));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Region.Spanning(At - half, At + half, Summary.Lower, Summary.Upper).Iter(body => body.Interior(path, frame, pen));
        }

        private float Half(PlotFrame frame) => (float)Width * frame.Plane.Bandwidth / 2f;
    }

    public sealed record Field : Figure {
        private static readonly Notation s_scalar = new Notation.Number();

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

        internal override Option<(int Index, Vector2 Value)> Walked(PlotPlane plane, Bearing toward, Option<(int Index, Vector2 Value)> from) {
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

        internal override string Spoken(PlotPlane plane, (int Index, Vector2 Value) datum, QuantityFormat format)
            => format.Culture.TextInfo.Listed(Seq(plane.Spoken(datum.Value, format))
                + Cell(datum.Index).Map(value => format.Write(Intensity.Bind(static axis => axis.Notation).IfNone(s_scalar), value)).ToSeq());

        private protected override Option<(int Index, Vector2 Value)> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
            => frame.Valued(local).Filter(at => frame.Plane.Contains(PhysicalAxis.Horizontal, None, at.X) && frame.Plane.Contains(PhysicalAxis.Vertical, None, at.Y)).Bind(at => {
                int column = GridIndex(frame.Plane.Fraction(PhysicalAxis.Horizontal, at.X), Columns);
                int row = GridIndex(frame.Plane.Fraction(PhysicalAxis.Vertical, at.Y), Rows);
                return Reading(frame.Plane, row * Columns + column);
            });

        private Option<(int Index, Vector2 Value)> Reading(PlotPlane plane, int index)
            => Cell(index).Map(_ => (index, new Vector2(plane.Value(PhysicalAxis.Horizontal, (index % Columns + 0.5f) / Columns),
                plane.Value(PhysicalAxis.Vertical, (index / Columns + 0.5f) / Rows))));

        private static int GridIndex(float share, int count) => int.Clamp(int.CreateSaturating(float.Floor(share * count)), 0, count - 1);

        internal float[] Fractions() => Intensity.Match(Some: axis => {
            float[] values = Values.Values.ToArray();
            axis.Fractions(values);
            return values;
        }, None: () => Values.Reach.Fractions(Values.Values.Span));
    }

    public sealed record Label(Figure Along, Seq<Span> Spans) : Figure {
        public float Offset { get; init; }

        internal override Reach Reached(PhysicalAxis along) => Along.Reached(along);
    }

    private sealed class PointIndex(Seq<SKPoint> points) {
        private readonly Func<Option<PhysicalAxis>, SpatialIndex<(SKPoint At, int Index)>> _projected = memo((Option<PhysicalAxis> along) => {
            Seq<(SKPoint At, int Index)> finite = points.Map(static (at, index) => (At: at, Index: index)).Filter(static point => Placeable(point.At))
                .Map(point => (At: Project(point.At, along), point.Index));
            return SpatialIndex.Of(along.Fold(finite, static (held, axis) => toSeq(held.OrderByDescending(point => axis.Of(point.At))))
                .Map(static point => (SKRect.Create(point.At, SKSize.Empty), point)));
        });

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

    private static readonly IScopedCache<(Figure Figure, PlotFrame Frame, float Radius), SKPath> s_hits =
        new ConcurrentLruBuilder<(Figure Figure, PlotFrame Frame, float Radius), SKPath>().WithCapacity(256).AsScopedCache().WithAtomicGetOrAdd().Build();
    private static readonly FastConcurrentLru<(Seq<Vector2> Values, PlotFrame Frame), PointIndex> s_display = new(capacity: 256);
    private static readonly Messages s_messages = Messages.Of(typeof(Figure).Assembly);

    public bool Continuous
        => this switch {
            Path or Curve or Graph => true,
            Region or Grid or Points or Bars or Box or Field or Label => false,
        };

    public virtual Seq<(int Index, Vector2 Value)> Data => Sampled.Map(static held => held.Values.Data(held.Domain)).IfNone([]);

    internal virtual Seq<Marker> Art => [];

    private protected virtual Option<(AxisRange Domain, Samples Values)> Sampled => None;

    private Option<Samples> Recorded => Sampled.Map(static held => held.Values) || (this switch {
        Field grid => Some(grid.Values),
        Graph graph => Some(graph.Probed),
        Path or Curve or Bars or Points or Box or Region or Grid or Label => None,
    });

    internal static bool Placeable(Vector2 at) => float.IsFinite(at.X) && float.IsFinite(at.Y);

    // --- [SUMMARIES]

    internal virtual Reach Reached(PhysicalAxis along) => Reach.Empty;

    internal virtual string Spoken(PlotPlane plane, (int Index, Vector2 Value) datum, QuantityFormat format) => plane.Spoken(datum.Value, format);

    public virtual Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
        => Data.Map(datum => new TabularDatum(datum.Index, datum.Value, None, Spoken(plane, datum, format))).Strict();

    public SeriesSummary Summarize(string label, PlotPlane plane, QuantityFormat format) {
        (int count, Option<AxisRange> xRange, Option<AxisRange> yRange, string description) = Describe(label, plane, format);
        Option<Summary> distribution = Recorded.Bind(static values => Summary.Of(values).ToOption()) || (this switch {
            Points or Path => Summary.Of(Samples.Owned([.. Data.Map(static datum => datum.Value.Y)])).ToOption(),
            Box box => Some(box.Summary),
            Curve or Graph or Bars or Field or Region or Grid or Label => None,
        });
        return new SeriesSummary(label, count, xRange, yRange, distribution, description);
    }

    internal (int Count, Option<AxisRange> XRange, Option<AxisRange> YRange, string Description) Describe(string label, PlotPlane plane, QuantityFormat format) {
        Option<AxisRange> xRange = Reached(PhysicalAxis.Horizontal).Range;
        Option<AxisRange> yRange = Reached(PhysicalAxis.Vertical).Range;
        int count = Recorded.Map(static values => values.FiniteCount).IfNone(() => this is Region ? 1 : Data.Count(static datum => Placeable(datum.Value)));
        Seq<string> ranges = plane.Dimensions.Choose(held => held.Along.Map(horizontal: xRange, vertical: yRange)
            .Map(range => s_messages.Write(format.Culture, "Extent.Between", ("low", held.Axis.Spoken(range.From, format)), ("high", held.Axis.Spoken(range.To, format)))));
        Seq<string> parts = Seq(label, s_messages.Write(format.Culture, "Chart.Points", ("count", count))).Filter(static part => !string.IsNullOrWhiteSpace(part)) + ranges;
        return (count, xRange, yRange, format.Culture.TextInfo.Listed(parts));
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

    public Option<(int Index, Vector2 Value)> Nearest(
        PlotFrame frame, SKPoint local, Option<PhysicalAxis> along = default, float reach = float.PositiveInfinity, Option<Func<SKPoint, bool>> clip = default) {
        Option<PhysicalAxis> measured = along || Some(PhysicalAxis.Horizontal).Filter(_ => Sampled.IsSome || this is Graph);
        return Closest(frame, local, along, reach, value => {
            SKPoint at = frame.Point(value);
            return Placeable(at) && measured.Map(axis => float.Abs(axis.Of(at) - axis.Of(local))).IfNone(() => SKPoint.Distance(at, local)) <= reach
                && frame.Plane.Dimensions.ForAll(held => held.Axis.Contains(held.Axis.Domain, held.Along.Of(value)))
                && clip.ForAll(shown => shown(at));
        });
    }

    private protected virtual Option<(int Index, Vector2 Value)> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted)
        => Sampled.Filter(_ => !along.Exists(static axis => axis == PhysicalAxis.Vertical)).Match(
            Some: held => frame.Valued(local).Filter(Placeable).Bind(at => held.Values.Nearest(held.Domain, at.X, frame.Plane.Ruler(PhysicalAxis.Horizontal),
                frame.Plane.Separable && frame.Matrix is { SkewX: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f } ? float.BitIncrement(reach / float.Abs(frame.Matrix.ScaleX))
                    : float.PositiveInfinity, admitted)),
            None: () => {
                Seq<(int Index, Vector2 Value)> data = Data.Strict();
                return ClosestDisplayed(data.Map(static datum => datum.Value), frame, local, along, admitted).Map(index => data[index]);
            });

    private static Option<int> ClosestDisplayed(Seq<Vector2> values, PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, Func<Vector2, bool> admitted) {
        (PointIndex points, SKPoint at) = Displayed(values, frame, local);
        return points.Closest(at, along, SKRect.Inflate(SKRect.Create(frame.Box.Location + (at - local), frame.Box.Size), 1f, 1f), index => admitted(values[index]));
    }

    private static (PointIndex Index, SKPoint Local) Displayed(Seq<Vector2> values, PlotFrame frame, SKPoint local) {
        (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
        return (s_display.GetOrAdd((values, anchored), static key => new PointIndex(key.Frame.Points(key.Values))), at);
    }

    internal virtual bool Walks(PhysicalAxis along) => along == PhysicalAxis.Horizontal;

    internal virtual Option<(int Index, Vector2 Value)> Walked(PlotPlane plane, Bearing toward, Option<(int Index, Vector2 Value)> from) {
        Option<AxisRange> visible = plane.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain);
        return toward.Along != PhysicalAxis.Horizontal ? None : Sampled.Match(
            Some: sampled => {
                (int low, int high) = sampled.Values.Covered(sampled.Domain, visible);
                int sign = visible.Exists(window => MathF.Sign(window.Span) != MathF.Sign(sampled.Domain.Span)) ? -toward.Sign : toward.Sign;
                int start = Target(from.Map(static datum => datum.Index), Stride(int.Max(1, high - low)), sign, low, high);
                return sampled.Values.Settled(sampled.Domain, start, sign, low, high);
            },
            None: () => {
                Seq<(int Index, Vector2 Value)> data = visible.Map(window => toSeq(Data.Filter(datum => window.Contains(datum.Value.X))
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
