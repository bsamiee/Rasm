using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.KdTree;
using NetTopologySuite.Operation.Buffer;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record Marker(Icon Icon, float Size);

public sealed record Nearest(Seq<Key> Plot, HashMap<Key, (int Index, Vector2 Value)> Data) {
    public Option<Vector2> Position { get; init; }
    public Option<PlotChannel> Channel { get; init; }
}

public sealed record TabularDatum(int Index, Vector2 Value, Option<float> Intensity, string Formatted);

public sealed record SeriesSummary(string Label, int Count, Option<AxisRange> XRange, Option<AxisRange> YRange, Option<Summary> Distribution, string Description);

public closed record Floor : IInterpolated<Floor> {
    internal Option<float> At(int index)
        => this switch {
            Baseline { Value: var value } => value,
            Lower { Samples: var samples } => samples.At(index),
        };

    internal Reach Reach
        => this switch {
            Baseline { Value: var value } => Reach.Of(value),
            Lower { Samples: var samples } => samples.Reach,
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

    public sealed record Baseline(float Value) : Floor;

    public sealed record Lower(Samples Samples) : Floor;
}

public closed record Figure : IInterpolated<Figure> {
    private static readonly FastConcurrentLru<(Figure Figure, PlotFrame Frame), HitGeometry> s_hitGeometry = new(capacity: 256);

    public bool Continuous
        => this switch {
            Path or Curve or Graph => true,
            Region or Grid or Points or Bars or Box or Field or Label => false,
        };

    public virtual Seq<(int Index, Vector2 Value)> Data => Sampled.Map(static held => held.Values.Data(held.Domain)).IfNone([]);

    private protected virtual Option<(AxisRange Domain, Samples Values)> Sampled => None;

    internal virtual Reach Reached(PhysicalAxis along) => Reach.Empty;

    public virtual Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
        => Data.Map(datum => new TabularDatum(datum.Index, datum.Value, None, Spoken(plane, datum, format))).Strict();

    public SeriesSummary Summarize(string label, PlotPlane plane, QuantityFormat format) {
        Option<AxisRange> xRange = Reached(PhysicalAxis.Horizontal).Range;
        Option<AxisRange> yRange = Reached(PhysicalAxis.Vertical).Range;
        Option<Summary> distribution = Sampled.Bind(static held => Summary.Of(held.Values).ToOption())
            || (this switch {
                Box box => box.Summary,
                Field field => Summary.Of(field.Values).ToOption(),
                Points or Path => Summary.Of(new Samples([.. Data.Map(static datum => datum.Value.Y)])).ToOption(),
                Graph graph => Summary.Of(graph.Probed).ToOption(),
                Region or Curve or Grid or Bars or Label => None,
            });
        int count = this switch {
            Field field => Enumerable.Range(0, field.Values.Values.Length).Count(index => field.Cell(index).IsSome),
            Graph graph => graph.Probed.Ordered.Length,
            Region => 1,
            Grid => 0,
            Path or Curve or Points or Bars or Box or Label => Data.Count,
        };
        string countText = string.Create(format.Culture, $"{count} points");
        string xText = xRange.Map(range => plane.Dimension(PhysicalAxis.Horizontal)
            .Map(axis => $"{axis.Spoken(range.From, format)} to {axis.Spoken(range.To, format)}").IfNone(string.Empty)).IfNone(string.Empty);
        string yText = yRange.Map(range => plane.Dimension(PhysicalAxis.Vertical)
            .Map(axis => $"{axis.Spoken(range.From, format)} to {axis.Spoken(range.To, format)}").IfNone(string.Empty)).IfNone(string.Empty);
        Seq<string> parts = Seq(label, countText, xText, yText).Filter(static part => !string.IsNullOrWhiteSpace(part)).Strict();
        return new SeriesSummary(label, count, xRange, yRange, distribution, string.Join(", ", parts));
    }

    public Option<Figure> Toward(Figure to, float progress)
        => (this, to) switch {
            _ when float.IsNaN(progress) => None,
            (Path source, Path other) when source.Vertices.Count == other.Vertices.Count
                && source.Holes.Map(static hole => hole.Count) == other.Holes.Map(static hole => hole.Count) => other with {
                    Vertices = Lerped(source.Vertices, other.Vertices, progress),
                    Holes = toSeq(source.Holes.Zip(other.Holes, (one, two) => Lerped(one, two, progress))),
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
                => source.Values.Toward(other.Values, progress).Map(Figure (values) => new Field(other.Columns, other.Rows, values)),
            (Label source, Label other) => source.Along.Toward(other.Along, progress).Map(Figure (along) => other with { Along = along }),
            _ => None,
        };

    public float Distance(Figure to)
        => (this, to) switch {
            (Path source, Path other) => toSeq(source.Vertices.Cons(source.Holes).Zip(other.Vertices.Cons(other.Holes), Apart))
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

    internal virtual void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) { }

    internal virtual bool Hits(PlotFrame frame, SKPoint local, float reach)
        => float.IsFinite(local.X) && float.IsFinite(local.Y) && float.IsFinite(reach) && reach >= 0f
            && s_hitGeometry.GetOrAdd((this, frame), static key => new HitGeometry(key.Figure, key.Frame)).Hits(local, reach);

    internal virtual Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
        => Sampled.Match(
            Some: held => frame.At(local).Bind(at => held.Values.Nearest(held.Domain, at.X)),
            None: () => {
                Seq<(int Index, Vector2 Value)> data = Data.Strict();
                return frame.Closest([.. data.Map(static datum => datum.Value)], local, along).Map(held => data[held.Index]);
            });

    internal virtual bool Walks(PhysicalAxis along) => along == PhysicalAxis.Horizontal;

    internal virtual Option<(int Index, Vector2 Value)> Walked(PlotPlane plane, Bearing toward, Option<(int Index, Vector2 Value)> from) {
        int shown = toward.Along == PhysicalAxis.Horizontal
            ? Sampled.Match(Some: held => held.Values.Shown(plane, held.Domain),
                None: () => Data.Count(datum => plane.Contains(PhysicalAxis.Horizontal, None, datum.Value.X))) : 0;
        return shown > 0 ? Stepped(from, toward.Granularity.Distance(1f, shown).Map(static stride => (int)stride),
            toward.Sign, plane.Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Domain)) : None;
    }

    internal virtual string Spoken(PlotPlane plane, (int Index, Vector2 Value) datum, QuantityFormat format) => plane.Spoken(datum.Value, format);

    private Option<(int Index, Vector2 Value)> Stepped(Option<(int Index, Vector2 Value)> from, Option<int> by, int sign,
        Option<AxisRange> visible = default)
        => Sampled.Match(Some: sampled => {
            (int low, int high) = sampled.Values.Covered(sampled.Domain, visible);
            int direction = visible.Exists(window => MathF.Sign(window.Span) != MathF.Sign(sampled.Domain.Span)) ? -sign : sign;
            return sampled.Values.Settled(sampled.Domain, Target(from.Map(static datum => datum.Index), by, direction, low, high), direction, low, high);
        }, None: () => {
            Seq<(int Index, Vector2 Value)> data = visible.Map(window => toSeq(Data.Filter(datum => window.Contains(datum.Value.X))
                .OrderBy(datum => MathF.Sign(window.Span) * datum.Value.X))).IfNone(() => Data).Strict();
            Option<int> current = from.Bind(held => data.FindIndex(datum => datum.Index == held.Index) switch { >= 0 and var index => Some(index), _ => None });
            return data.At(Target(current, by, sign, 0, data.Count - 1));
        });

    private static int Target(Option<int> from, Option<int> by, int sign, int low, int high)
        => from.Bind(index => by.Map(stride => index + (long)sign * stride))
            .Map(next => (int)long.Clamp(next, low, int.Max(low, high))).IfNone(by.IsSome == (sign > 0) ? low : high);

    internal virtual float Weight(PlotFrame frame, Pen pen) => 1f;

    internal virtual Seq<Marker> Art => [];

    internal virtual Seq<(Marker Marker, SKPoint At, float Degrees)> Markers(SKPath edge) => [];

    private static Seq<Vector2> Lerped(Seq<Vector2> from, Seq<Vector2> to, float progress) {
        Vector2[] blended = new Vector2[to.Count];
        TensorPrimitives.Lerp(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan()), progress,
            MemoryMarshal.Cast<Vector2, float>(blended.AsSpan()));
        return toSeq(blended);
    }

    private static float Apart(Seq<Vector2> from, Seq<Vector2> to)
        => from.Count == to.Count && !from.IsEmpty
            ? TensorPrimitives.Distance(MemoryMarshal.Cast<Vector2, float>(from.AsSpan()), MemoryMarshal.Cast<Vector2, float>(to.AsSpan())) : 0f;

    private static float Apart<T>(Option<T> from, Option<T> to) where T : IInterpolated<T> => from.Bind(source => to.Map(source.Distance)).IfNone(0f);

    internal static bool Placeable(Vector2 at) => float.IsFinite(at.X) && float.IsFinite(at.Y);

    private static Seq<Vector2[]> Unbroken(Vector2[] fractions) => Samples.Runs(System.Array.ConvertAll(fractions, Placeable), 0, fractions.Length).Map(run => fractions[run.Start..run.End]);

    private static Option<T> Blended<T>(Option<T> from, Option<T> to, float progress) where T : IInterpolated<T>
        => to.Map(target => from.Bind(source => source.Toward(target, progress)).IfNone(target));

    private static float Turned(SKPoint from, SKPoint to) => float.RadiansToDegrees(MathF.Atan2(to.Y - from.Y, to.X - from.X));

    public sealed record Path(Seq<Vector2> Vertices) : Figure {
        private static readonly FastConcurrentLru<(Path Path, PlotFrame Frame), DisplayPointIndex> s_displayVertices = new(capacity: 128);

        public bool Closed { get; init; }
        public Interpolation Interpolation { get; init; } = Interpolation.Linear;
        public Option<Marker> Start { get; init; }
        public Option<Marker> End { get; init; }
        public Option<Samples> Widths { get; init; }
        public Seq<Seq<Vector2>> Holes { get; init; }

        public override Seq<(int Index, Vector2 Value)> Data => Vertices.Map(static (at, index) => (Index: index, Value: at));

        internal override Seq<Marker> Art => Start.ToSeq() + End.ToSeq();

        internal override Reach Reached(PhysicalAxis along) => Reach.Of([.. Vertices.Map(along.Of)]);

        internal override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => s_displayVertices.GetOrAdd((this, frame), static key => new DisplayPointIndex(key.Path.Vertices, key.Frame))
                .Closest(local, along).Map(held => (held.Index, Value: Vertices[held.Index]));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            path.FillType = Holes.IsEmpty ? path.FillType : SKPathFillType.EvenOdd;
            Vertices.Cons(Holes).AsEnumerable().ForEach((loop, index) => {
                bool closed = Closed || index > 0;
                Vector2[] placed = frame.Plane.Wrapped(loop);
                SKPoint[] Segment(Vector2 from, Vector2 to) {
                    (SKPoint start, SKPoint end) = pen.Snapped(frame.Projected(from), frame.Projected(to));
                    return [start, end];
                }

                (closed ? Seq(Ring(placed)).Filter(static ring => ring.Length > 0) : Unbroken(placed)).Iter(line =>
                    Interpolation.Edges(path, (Interpolation == Interpolation.Linear, line) switch {
                        (true, [var from, var to]) when !closed && frame.Plane.Separable => Segment(from, to),
                        (true, _) => frame.Walked(line, closed, pen),
                        _ => [.. frame.Projected(line).DistinctUntilChanged()],
                    }, Interpolation.Chords, pen.Density, closed));
            });
        }

        private static Vector2[] Ring(Vector2[] placed)
            => System.Array.FindAll(placed, Placeable) switch {
                [var first, _, .., var last] ring when first == last => ring[..^1],
                var ring => ring,
            };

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

    public sealed record Region : Figure {
        public Option<AxisRange> First { get; init; }
        public Option<AxisRange> Second { get; init; }

        internal override Reach Reached(PhysicalAxis along) => along.Map(horizontal: First, vertical: Second).Map(static range => Reach.Of(range.From, range.To)).IfNone(Reach.Empty);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, First), frame.Plane.Spans(PhysicalAxis.Vertical, Second));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Contains(local, First, Second);

        public static Option<Region> Spanning(float left, float right, float low, float high)
            => (AxisRange.Validated(left, right), AxisRange.Validated(low, high))
                .Apply(static (across, up) => new Region { First = across, Second = up }).As().ToOption();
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

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            Samples placed = Samples.On(frame.Plane.Dimension(PhysicalAxis.Vertical));
            Lines(frame, pen, placed, placed.Runs(placed.Visible(frame.Plane, Domain))).Iter(line => Traced(path, frame, pen, Shaping(frame, pen), line));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => Fill.Iter(floor => {
                Samples placed = Samples.On(frame.Plane.Dimension(PhysicalAxis.Vertical));
                Seq<(int Start, int End)> runs = placed.Runs(placed.Visible(frame.Plane, Domain));
                Seq<(int Start, int End)> shared = floor switch {
                    Floor.Lower { Samples: var paired } => runs.Bind(paired.Runs),
                    Floor.Baseline => runs,
                };
                Seq<Vector2[]> upper = Lines(frame, pen, placed, shared);
                (Interpolation shape, Seq<Vector2[]> under) = floor switch {
                    Floor.Baseline { Value: var value } => (Interpolation.Linear, Levelled(upper, frame.Plane.Fraction(PhysicalAxis.Vertical, value))),
                    Floor.Lower { Samples: var bound } => (Shaping(frame, pen), Lines(frame, pen, bound, shared)),
                };
                upper.Zip(under.Map(static line => System.Array.ConvertAll(line, static at => at with { Y = Axis.Bounded(at.Y) }))).Iter(pair => {
                    using Outline.Traced forth = Outline.Of(traced => Traced(traced, frame, pen, shape, pair.Second));
                    using Outline.Traced back = Outline.Of(traced => traced.ReverseAddPath(forth.Path));
                    Traced(path, frame, pen, Shaping(frame, pen), pair.First);
                    path.AddPath(back.Path, SKPathAddMode.Extend);
                    path.Close();
                });
            });

        private static Seq<Vector2[]> Levelled(Seq<Vector2[]> upper, float level) => upper.Map(line => (Vector2[])[line[0] with { Y = level }, line[^1] with { Y = level }]);

        private Seq<Vector2[]> Lines(PlotFrame frame, Pen pen, Samples samples, Seq<(int Start, int End)> runs)
            => samples.Decimated(frame.Plane, Domain, Columns(frame, pen), runs).Map(line => Step.Map<Vector2[]>(step => [
                    .. line.Window(2, pair => {
                        float jump = float.Lerp(pair[0].X, pair[1].X, (float)step);
                        return (Vector2[])[pair[0], pair[0] with { X = jump }, pair[1] with { X = jump }];
                    }).SelectMany(static stair => stair),
                    line[^1],
                ]).IfNone(line)).Strict();

        private Interpolation Shaping(PlotFrame frame, Pen pen) => Step.IsNone && Samples.Values.Length <= Columns(frame, pen) ? Interpolation : Interpolation.Linear;

        private static void Traced(SKPathBuilder path, PlotFrame frame, Pen pen, Interpolation shape, Vector2[] line)
            => shape.Edges(path, shape == Interpolation.Linear ? frame.Walked(line, closed: false, pen) : frame.Projected(line),
                _ => System.Array.ConvertAll(line, at => Math.Abs((double)at.X - line[0].X)), pen.Density, closed: false);

        private static float Columns(PlotFrame frame, Pen pen) => frame.Pixels(PhysicalAxis.Horizontal) * pen.Density;
    }

    public sealed record Graph(AxisRange Domain, Func<float, float> Function) : Figure {
        internal Samples Probed => new(Generate.LinearSpacedMap(256, 0d, 1d, Probe));

        internal float Probe(double fraction) => Function((float)double.Lerp(Domain.From, Domain.To, fraction));

        public override Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
            => Probed.Data(Domain).Map(datum => new TabularDatum(datum.Index, datum.Value, None, Spoken(plane, datum, format))).Strict();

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

        internal override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.At(local)
               where Domain.Contains(at.X)
               let value = Function(at.X)
               where float.IsFinite(value) && float.IsFinite(frame.Plane.Fraction(PhysicalAxis.Vertical, value))
               select (Index: 0, Value: new Vector2(at.X, value));
    }

    public sealed record Grid(PhysicalAxis Along) : Figure {
        public bool Major { get; init; } = true;
        public Option<float> Spacing { get; init; }
        public Option<Seq<(float Value, bool Major)>> Ticks { get; init; }

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => System.Array.ForEach(Placed(frame, pen, Some(Major)), at => frame.Plane.GridLine(path, frame, pen, Along, at));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => false;

        internal override float Weight(PlotFrame frame, Pen pen)
            => Major || (Ticks.IsSome && Spacing.IsNone) ? 1f : float.Clamp(Placed(frame, pen, None).Window(2, static pair => MathF.Abs(pair[1] - pair[0])).DefaultIfEmpty(0f).Min()
                * frame.Pixels(Along) / Spacing.IfNone(pen.Spacing) - 1f, 0f, 1f);

        private float[] Placed(PlotFrame frame, Pen pen, Option<bool> major)
            => frame.Plane.Dimension(Along).Map(axis => axis.Fractions([.. Ticks.IfNone(() => axis.Ticks(Spacing.IfNone(pen.Spacing) / frame.Pixels(Along)))
                .Filter(tick => float.IsFinite(tick.Value) && axis.Domain.Contains(tick.Value) && major.ForAll(wanted => tick.Major == wanted)).Map(static tick => tick.Value)]).ToArray()).IfNone([]);
    }

    public sealed record Points(Seq<Vector2> At) : Figure {
        private static readonly ConditionalWeakTable<Points, DataPointIndex> s_dataPoints = [];
        private static readonly FastConcurrentLru<(Points Points, PlotFrame Frame), DisplayPointIndex> s_displayPoints = new(capacity: 128);

        public Option<Samples> Values { get; init; }
        public Option<Samples> Sizes { get; init; }
        public Option<Samples> Opacity { get; init; }
        public Option<Marker> Marker { get; init; }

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

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => Closest(frame, local, None).Exists(held => held.Apart <= reach);

        internal override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => Closest(frame, local, along).Map(held => (held.Index, Value: At[held.Index]));

        private Option<(int Index, float Apart)> Closest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => along.IsNone && frame.IsIsotropicLinear
                ? frame.Valued(local).Filter(Placeable)
                    .Bind(at => s_dataPoints.GetValue(this, static points => new DataPointIndex(points.At)).Nearest(at))
                    .Map(index => (index, SKPoint.Distance(frame.Point(At[index]), local)))
                : s_displayPoints.GetOrAdd((this, frame), static key => new DisplayPointIndex(key.Points.At, key.Frame)).Closest(local, along);

        private Seq<(SKPoint At, Option<float> Size)> Dots(PlotFrame frame)
            => Marker.IsSome ? [] : frame.Points(At).Map((at, index) => (At: at, Size: Sizes.Bind(sizes => sizes.At(index)))).Filter(static held => Placeable(held.At));
    }

    public sealed record Bars(AxisRange Domain, Samples Values) : Figure {
        public Bars(Samples values) : this(values.Indexed, values) { }

        public Floor Floor { get; init; } = new Floor.Baseline(0f);
        public Fraction Width { get; init; } = Fraction.MaxValue;
        public Factor MinimumPixels { get; init; } = Factor.Unit;

        private protected override Option<(AxisRange Domain, Samples Values)> Sampled => (Domain, Values);

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) => Interior(path, frame, pen);

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static bars => bars.Values.Spanned(bars.Domain, 0.5d), vertical: static bars => bars.Floor.Reach.Joined(bars.Values.Reach));

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) {
            PlotPlane plane = frame.Plane;
            (Axis across, Axis up) = (plane.Ruler(PhysicalAxis.Horizontal), plane.Ruler(PhysicalAxis.Vertical));
            (int start, int end) = Values.Visible(plane, Domain);
            float columns = frame.Pixels(PhysicalAxis.Horizontal) * pen.Density / (float)MinimumPixels;
            int stride = (Floor, columns) switch {
                (Floor.Baseline { Value: var floor }, > 0f and < float.PositiveInfinity) when plane.Separable
                    && Values.Extent.Exists(reach => reach.Low >= floor) => int.Max(1, int.CreateSaturating(float.Ceiling((end - start) / columns))),
                (Floor.Baseline or Floor.Lower, _) => 1,
            };
            int first = start / stride;
            int last = (end - 1) / stride;
            SKRect[] bars = [.. toSeq(Enumerable.Range(first, start == end ? 0 : last - first + 1)).Choose(group => Bar(plane, group * stride, stride))];
            plane.Fractions(System.Array.ConvertAll(bars, static bar => new Vector2(bar.Left, bar.Top)))
                .Zip(plane.Fractions(System.Array.ConvertAll(bars, static bar => new Vector2(bar.Right, bar.Bottom))))
                .ForEach(bar => plane.Enclose(path, frame, pen, across.Covered(bar.First.X, bar.Second.X), up.Covered(bar.First.Y, bar.Second.Y)));
        }

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach)
            => (from at in frame.Valued(local)
                from datum in Values.Nearest(Domain, at.X)
                from bar in Bar(frame.Plane, datum.Index)
                from region in Region.Spanning(bar.Left, bar.Right, bar.Top, bar.Bottom)
                select region).Exists(region => region.Hits(frame, local, reach));

        private Option<SKRect> Bar(PlotPlane plane, int index, int stride = 1) {
            int count = int.Min(stride, Values.Values.Length - index);
            float half = count * (float)Width * plane.Bandwidth * float.Abs((float)Values.Slot(Domain)) / 2f;
            float center = float.Lerp(Values.Across(Domain, index), Values.Across(Domain, index + count - 1), 0.5f);
            float top = count is 1 ? Values.Values.Span[index] : Values.Peak(index, index + count);
            return Some(new SKRect(center - half, Floor.At(index).IfNone(float.NaN), center + half, top))
                .Filter(static bar => bar.Width > 0f && float.IsFinite(bar.Height) && bar.Height is not 0f);
        }
    }

    public sealed record Box(float At, Summary Summary) : Figure {
        public Fraction Width { get; init; } = Fraction.MaxValue;

        public override Seq<(int Index, Vector2 Value)> Data => [(0, new Vector2(At, Summary.Median))];

        internal override Reach Reached(PhysicalAxis along)
            => along.Switch(this, horizontal: static box => Reach.Of(box.At - 0.5f, box.At + 0.5f), vertical: static box => Reach.Of(box.Summary.Minimum, box.Summary.Maximum));

        internal override void Edges(SKPathBuilder path, PlotFrame frame, Pen pen) {
            float half = Half(frame);
            Interior(path, frame, pen);
            Seq<Seq<Vector2>>([new(At - half, Summary.Median), new(At + half, Summary.Median)],
                [new(At, Summary.Minimum), new(At, Summary.Lower)], [new(At, Summary.Upper), new(At, Summary.Maximum)])
                .Iter(whisker => new Path(whisker).Edges(path, frame, pen));
        }

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen) => Body(frame).Iter(body => body.Interior(path, frame, pen));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => Body(frame).Exists(body => body.Hits(frame, local, reach));

        private Option<Region> Body(PlotFrame frame) {
            float half = Half(frame);
            return Region.Spanning(At - half, At + half, Summary.Lower, Summary.Upper);
        }

        private float Half(PlotFrame frame) => (float)Width * frame.Plane.Bandwidth / 2f;
    }

    public sealed record Field : Figure {
        private static readonly Notation s_scalar = new Notation.Number();

        internal Field(int columns, int rows, Samples values) => (Columns, Rows, Values) = (columns, rows, values);

        public int Columns { get; }
        public int Rows { get; }
        public Samples Values { get; }
        public Option<Axis> Intensity { get; init; }

        public Option<float> Cell(int index) => Values.At(index).Filter(float.IsFinite);

        [MethodShape]
        public static Fin<Field> Validated(int columns, int rows, Samples values)
            => Fault.Unless(columns > 0 && rows > 0 && Math.BigMul(columns, rows) == values.Values.Length, UIReason.Range, (columns, rows, values.Values.Length))
                .Map(_ => new Field(columns, rows, values));

        public override Seq<TabularDatum> Tabular(PlotPlane plane, QuantityFormat format)
            => toSeq(Enumerable.Range(0, Values.Values.Length)).Choose(index => Cell(index).Map(intensity => {
                Vector2 center = Center(plane, index % Columns, index / Columns);
                return new TabularDatum(index, center, intensity, Spoken(plane, (index, center), format));
            })).Strict();

        internal override void Interior(SKPathBuilder path, PlotFrame frame, Pen pen)
            => frame.Plane.Enclose(path, frame, pen, frame.Plane.Spans(PhysicalAxis.Horizontal, None), frame.Plane.Spans(PhysicalAxis.Vertical, None));

        internal override bool Hits(PlotFrame frame, SKPoint local, float reach) => frame.Contains(local, None, None);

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
                return Cell(index).Map(_ => (Index: index, Value: Center(plane, column, row)));
            }).Head || from;
        }

        internal override string Spoken(PlotPlane plane, (int Index, Vector2 Value) datum, QuantityFormat format)
            => format.Culture.TextInfo.Listed(Seq(plane.Spoken(datum.Value, format))
                + Cell(datum.Index).Map(value => format.Write(Intensity.Bind(static axis => axis.Notation).IfNone(s_scalar), value)).ToSeq());

        internal override Option<(int Index, Vector2 Value)> Nearest(PlotFrame frame, SKPoint local, Option<PhysicalAxis> along)
            => from at in frame.Valued(local).Filter(_ => frame.Contains(local, None, None))
               let column = int.Clamp(int.CreateSaturating(MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Horizontal, at.X) * Columns)), 0, Columns - 1)
               let row = int.Clamp(int.CreateSaturating(MathF.Floor(frame.Plane.Fraction(PhysicalAxis.Vertical, at.Y) * Rows)), 0, Rows - 1)
               let index = row * Columns + column
               where Cell(index).IsSome
               select (Index: index, Value: Center(frame.Plane, column, row));

        private Vector2 Center(PlotPlane plane, int column, int row)
            => new(plane.Value(PhysicalAxis.Horizontal, (column + 0.5f) / Columns), plane.Value(PhysicalAxis.Vertical, (row + 0.5f) / Rows));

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
}

// --- [INDEXES] -------------------------------------------------------------------------

file readonly record struct HitSegment(SKPoint Start, SKPoint End);

file sealed class HitRing(ImmutableArray<SKPoint> vertices) {
    internal ImmutableArray<SKPoint> Vertices { get; } = vertices;
}

file sealed class HitGeometry {
    private const float Flatness = 0.5f;
    private const int MaxDepth = 8;

    private readonly SKRect _bounds;
    private readonly SKRect _fillBounds;
    private readonly SKPathFillType _fillType;
    private readonly SpatialIndex<HitSegment> _edges;
    private readonly SpatialIndex<HitRing> _rings;

    internal HitGeometry(Figure figure, PlotFrame frame) {
        using Outline.Traced interior = Outline.Of(path => figure.Interior(path, frame, Pen.Hit));
        using Outline.Traced edges = Outline.Of(path => figure.Edges(path, frame, Pen.Hit));
        _fillType = interior.Path.FillType;
        _fillBounds = interior.Path.Bounds;
        _bounds = SKRect.Union(_fillBounds, edges.Path.Bounds);
        (_, Seq<(SKRect Bounds, HitRing Ring)> rings) = Flatten(interior.Path, forceClose: true);
        (Seq<(SKRect Bounds, HitSegment Segment)> segments, _) = Flatten(edges.Path, forceClose: false);
        _rings = SpatialIndex.Of(rings);
        _edges = SpatialIndex.Of(segments);
    }

    internal bool Hits(SKPoint local, float reach) {
        if (!SKRect.Inflate(_bounds, reach, reach).Contains(local))
            return false;

        if (_rings.Count > 0 && _fillBounds.Contains(local)) {
            SKRect ray = new(local.X, local.Y, _fillBounds.Right, local.Y);
            (int crossings, int winding) = _rings.Query(ray).Fold((Crossings: 0, Winding: 0), (acc, ring) => {
                ReadOnlySpan<SKPoint> pts = ring.Vertices.AsSpan();
                int count = pts.Length;
                int localCross = 0;
                int localWind = 0;
                for (int i = 0, j = count - 1; i < count; j = i++) {
                    SKPoint a = pts[j];
                    SKPoint b = pts[i];
                    bool aBelow = a.Y <= local.Y;
                    bool bBelow = b.Y <= local.Y;
                    if (aBelow == bBelow)
                        continue;

                    float crossX = a.X + (local.Y - a.Y) * (b.X - a.X) / (b.Y - a.Y);
                    if (crossX < local.X)
                        continue;

                    localCross++;
                    localWind += aBelow ? 1 : -1;
                }

                return (acc.Crossings + localCross, acc.Winding + localWind);
            });
            bool filled = _fillType switch {
                SKPathFillType.EvenOdd => (crossings & 1) is 1,
                SKPathFillType.Winding => winding is not 0,
                SKPathFillType.InverseEvenOdd => (crossings & 1) is 0,
                SKPathFillType.InverseWinding => winding is 0,
            };
            if (filled)
                return true;
        }

        if (reach <= 0f || _edges.Count is 0)
            return false;

        float reachSquared = reach * reach;
        SKRect probe = SKRect.Inflate(SKRect.Create(local, SKSize.Empty), reach, reach);
        return _edges.Query(probe).Exists(segment => {
            float dx = segment.End.X - segment.Start.X;
            float dy = segment.End.Y - segment.Start.Y;
            float lenSq = dx * dx + dy * dy;
            float t = lenSq > 0f ? float.Clamp(((local.X - segment.Start.X) * dx + (local.Y - segment.Start.Y) * dy) / lenSq, 0f, 1f) : 0f;
            float px = segment.Start.X + t * dx - local.X;
            float py = segment.Start.Y + t * dy - local.Y;
            return px * px + py * py <= reachSquared;
        });
    }

    private static (Seq<(SKRect Bounds, HitSegment Segment)> Segments, Seq<(SKRect Bounds, HitRing Ring)> Rings) Flatten(SKPath path, bool forceClose) {
        Seq<(SKRect Bounds, HitSegment Segment)> segments = [];
        Seq<(SKRect Bounds, HitRing Ring)> rings = [];
        ImmutableArray<SKPoint>.Builder current = ImmutableArray.CreateBuilder<SKPoint>();
        SKPoint start = SKPoint.Empty;
        SKPoint cursor = SKPoint.Empty;
        bool open = false;
        Span<SKPoint> pts = stackalloc SKPoint[4];
        using SKPath.Iterator iterator = path.CreateIterator(forceClose);

        void EmitSegment(SKPoint from, SKPoint to) {
            if (!Figure.Placeable(from) || !Figure.Placeable(to))
                return;
            SKRect rect = new SKRect(from.X, from.Y, to.X, to.Y).Standardized;
            segments = segments.Add((rect, new HitSegment(from, to)));
            current.Add(to);
        }

        void FlushRing(bool closed) {
            if (closed && current.Count >= 3) {
                ImmutableArray<SKPoint> ring = current.ToImmutable();
                ReadOnlySpan<SKPoint> span = ring.AsSpan();
                SKRect box = SKRect.Create(span[0], SKSize.Empty);
                for (int i = 1; i < span.Length; i++)
                    box = new SKRect(float.Min(box.Left, span[i].X), float.Min(box.Top, span[i].Y), float.Max(box.Right, span[i].X), float.Max(box.Bottom, span[i].Y));
                rings = rings.Add((box, new HitRing(ring)));
            }

            current.Clear();
            open = false;
        }

        while (true) {
            SKPathVerb verb = iterator.Next(pts);
            switch (verb) {
                case SKPathVerb.Move:
                    FlushRing(closed: false);
                    start = pts[0];
                    cursor = pts[0];
                    if (Figure.Placeable(start))
                        current.Add(start);
                    open = true;
                    break;
                case SKPathVerb.Line:
                    EmitSegment(pts[0], pts[1]);
                    cursor = pts[1];
                    break;
                case SKPathVerb.Quad:
                    FlattenQuad(pts[0], pts[1], pts[2], 0, EmitSegment);
                    cursor = pts[2];
                    break;
                case SKPathVerb.Conic:
                    FlattenConic(pts[0], pts[1], pts[2], iterator.ConicWeight(), 0, EmitSegment);
                    cursor = pts[2];
                    break;
                case SKPathVerb.Cubic:
                    FlattenCubic(pts[0], pts[1], pts[2], pts[3], 0, EmitSegment);
                    cursor = pts[3];
                    break;
                case SKPathVerb.Close:
                    if (open && cursor != start)
                        EmitSegment(cursor, start);
                    FlushRing(closed: true);
                    break;
                case SKPathVerb.Done:
                    FlushRing(closed: false);
                    return (segments, rings);
            }
        }
    }

    private static void FlattenQuad(SKPoint p0, SKPoint p1, SKPoint p2, int depth, Action<SKPoint, SKPoint> emit) {
        SKPoint mid = new((p0.X + 2f * p1.X + p2.X) * 0.25f, (p0.Y + 2f * p1.Y + p2.Y) * 0.25f);
        SKPoint chord = new((p0.X + p2.X) * 0.5f, (p0.Y + p2.Y) * 0.5f);
        if (depth >= MaxDepth || SKPoint.DistanceSquared(mid, chord) <= Flatness * Flatness) {
            emit(p0, p2);
            return;
        }

        SKPoint q0 = new((p0.X + p1.X) * 0.5f, (p0.Y + p1.Y) * 0.5f);
        SKPoint q1 = new((p1.X + p2.X) * 0.5f, (p1.Y + p2.Y) * 0.5f);
        FlattenQuad(p0, q0, mid, depth + 1, emit);
        FlattenQuad(mid, q1, p2, depth + 1, emit);
    }

    private static void FlattenConic(SKPoint p0, SKPoint p1, SKPoint p2, float weight, int depth, Action<SKPoint, SKPoint> emit) {
        float denom = 1f + weight;
        if (!float.IsFinite(denom) || denom <= 0f) {
            emit(p0, p2);
            return;
        }

        SKPoint mid = new((p0.X + 2f * weight * p1.X + p2.X) / (2f * denom), (p0.Y + 2f * weight * p1.Y + p2.Y) / (2f * denom));
        SKPoint chord = new((p0.X + p2.X) * 0.5f, (p0.Y + p2.Y) * 0.5f);
        if (depth >= MaxDepth || SKPoint.DistanceSquared(mid, chord) <= Flatness * Flatness) {
            emit(p0, p2);
            return;
        }

        float subWeight = MathF.Sqrt((1f + weight) * 0.5f);
        SKPoint q0 = new((p0.X + weight * p1.X) / denom, (p0.Y + weight * p1.Y) / denom);
        SKPoint q1 = new((weight * p1.X + p2.X) / denom, (weight * p1.Y + p2.Y) / denom);
        FlattenConic(p0, q0, mid, subWeight, depth + 1, emit);
        FlattenConic(mid, q1, p2, subWeight, depth + 1, emit);
    }

    private static void FlattenCubic(SKPoint p0, SKPoint p1, SKPoint p2, SKPoint p3, int depth, Action<SKPoint, SKPoint> emit) {
        float dx = p3.X - p0.X;
        float dy = p3.Y - p0.Y;
        float d1 = MathF.Abs((p1.X - p3.X) * dy - (p1.Y - p3.Y) * dx);
        float d2 = MathF.Abs((p2.X - p3.X) * dy - (p2.Y - p3.Y) * dx);
        float limit = Flatness * (dx * dx + dy * dy);
        if (depth >= MaxDepth || (d1 + d2) * (d1 + d2) <= limit) {
            emit(p0, p3);
            return;
        }

        SKPoint p01 = new((p0.X + p1.X) * 0.5f, (p0.Y + p1.Y) * 0.5f);
        SKPoint p12 = new((p1.X + p2.X) * 0.5f, (p1.Y + p2.Y) * 0.5f);
        SKPoint p23 = new((p2.X + p3.X) * 0.5f, (p2.Y + p3.Y) * 0.5f);
        SKPoint p012 = new((p01.X + p12.X) * 0.5f, (p01.Y + p12.Y) * 0.5f);
        SKPoint p123 = new((p12.X + p23.X) * 0.5f, (p12.Y + p23.Y) * 0.5f);
        SKPoint mid = new((p012.X + p123.X) * 0.5f, (p012.Y + p123.Y) * 0.5f);
        FlattenCubic(p0, p01, p012, mid, depth + 1, emit);
        FlattenCubic(mid, p123, p23, p3, depth + 1, emit);
    }
}

file sealed class PointBucket(int index) {
    internal int Index { get; } = index;
}

file static class BalancedKd {
    internal static Option<KdTree<PointBucket>> Build(ImmutableArray<(double X, double Y, int Index)> points) {
        if (points.Length <= SpatialIndex.TreeThreshold)
            return None;

        (double X, double Y, int Index)[] distinct = [.. points
            .GroupBy(static p => (p.X, p.Y))
            .Select(static group => (group.Key.X, group.Key.Y, Index: group.Min(static p => p.Index)))];
        KdTree<PointBucket> tree = new();
        Insert(tree, distinct.AsSpan(), depth: 0);
        return tree;
    }

    private static void Insert(KdTree<PointBucket> tree, Span<(double X, double Y, int Index)> slice, int depth) {
        if (slice.IsEmpty)
            return;

        if ((depth & 1) is 0)
            slice.Sort(static (a, b) => a.X.CompareTo(b.X) is not 0 and var dx ? dx : a.Y.CompareTo(b.Y));
        else
            slice.Sort(static (a, b) => a.Y.CompareTo(b.Y) is not 0 and var dy ? dy : a.X.CompareTo(b.X));

        int mid = slice.Length / 2;
        (double x, double y, int index) = slice[mid];
        _ = tree.Insert(new Coordinate(x, y), new PointBucket(index));
        Insert(tree, slice[..mid], depth + 1);
        Insert(tree, slice[(mid + 1)..], depth + 1);
    }
}

file sealed class DataPointIndex {
    private readonly ImmutableArray<(double X, double Y, int Index)> _points;
    private readonly Option<KdTree<PointBucket>> _tree;

    internal DataPointIndex(Seq<Vector2> points) {
        _points = [.. Enumerable.Range(0, points.Count)
            .Where(index => Figure.Placeable(points[index]))
            .Select(index => ((double)Samples.Canonical(points[index].X), (double)Samples.Canonical(points[index].Y), index))];
        _tree = BalancedKd.Build(_points);
    }

    internal Option<int> Nearest(Vector2 data)
        => _points.Length is 0
            ? None
            : _tree.Match(
                Some: tree => Optional(tree.NearestNeighbor(new Coordinate(data.X, data.Y))).Map(static node => node.Data.Index),
                None: () => _points.AsEnumerable().MinBy(point => {
                    double dx = point.X - data.X;
                    double dy = point.Y - data.Y;
                    return dx * dx + dy * dy;
                }).Index);
}

file sealed class DisplayPointIndex {
    private readonly ImmutableArray<(double X, double Y, int Index)> _points;
    private readonly Option<KdTree<PointBucket>> _tree;
    private readonly int[] _orderX;
    private readonly float[] _sortedX;
    private readonly int[] _orderY;
    private readonly float[] _sortedY;

    internal DisplayPointIndex(Seq<Vector2> values, PlotFrame frame) {
        SKPoint[] placed = frame.Placed(values);
        _points = [.. Enumerable.Range(0, placed.Length)
            .Where(index => Figure.Placeable(placed[index]))
            .Select(index => ((double)Samples.Canonical(placed[index].X), (double)Samples.Canonical(placed[index].Y), index))];
        _tree = BalancedKd.Build(_points);
        _orderX = [.. _points.OrderBy(static p => p.X).ThenBy(static p => p.Index).Select(static p => p.Index)];
        _sortedX = System.Array.ConvertAll(_orderX, index => placed[index].X);
        _orderY = [.. _points.OrderBy(static p => p.Y).ThenBy(static p => p.Index).Select(static p => p.Index)];
        _sortedY = System.Array.ConvertAll(_orderY, index => placed[index].Y);
    }

    internal Option<(int Index, float Apart)> Closest(SKPoint local, Option<PhysicalAxis> along)
        => _points.Length is 0 || !Figure.Placeable(local)
            ? None
            : along.Match(
                Some: axis => axis.Switch(
                    (Self: this, Local: local),
                    horizontal: static held => SearchAxis(held.Self._sortedX, held.Self._orderX, held.Local.X),
                    vertical: static held => SearchAxis(held.Self._sortedY, held.Self._orderY, held.Local.Y)),
                None: () => _tree.Match(
                    Some: tree => Optional(tree.NearestNeighbor(new Coordinate(local.X, local.Y)))
                        .Map(node => (node.Data.Index, (float)Math.Hypot(node.X - local.X, node.Y - local.Y))),
                    None: () => {
                        (double x, double y, int index) best = _points.AsEnumerable().MinBy(point => {
                            double dx = point.X - local.X;
                            double dy = point.Y - local.Y;
                            return dx * dx + dy * dy;
                        });
                        return (best.index, (float)Math.Hypot(best.x - local.X, best.y - local.Y));
                    }));

    private static Option<(int Index, float Apart)> SearchAxis(float[] values, int[] order, float target) {
        if (values.Length is 0)
            return None;
        int rank = System.Array.BinarySearch(values, target) switch { < 0 and var past => ~past, var exact => exact };
        int chosen = rank switch {
            0 => 0,
            var at when at >= values.Length => values.Length - 1,
            var at => MathF.Abs(values[at - 1] - target) <= MathF.Abs(values[at] - target) ? at - 1 : at,
        };
        return (order[chosen], MathF.Abs(values[chosen] - target));
    }
}
