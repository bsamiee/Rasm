using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using ProjNet.CoordinateSystems.Transformations;
using ProjNet.Geometries;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Text;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlotChannel(Key Id, PhysicalAxis Along) {
    public Option<string> Unit { get; init; }

    public bool Compatible(PlotChannel other)
        => Id == other.Id && Along == other.Along && Axis.SameUnit(Unit, other.Unit);

    public bool Compatible(PlotPlane plane, Option<PlotChannel> target)
        => plane.Dimension(Along).Exists(axis => target.Match(
            Some: Compatible,
            None: () => Unit.IsNone || Axis.SameUnit(Unit, axis.Unit)));
}

public closed record PlotPlane : IInterpolated<PlotPlane> {
    public sealed record Cartesian(Axis X, Axis Y) : PlotPlane {
        public static Cartesian Unit { get; } = new(AxisRange.Unit, AxisRange.Unit);

        public Option<Factor> FrameAspect { get; init; }
        public Option<(ImageFit Fit, SKSize Source)> FrameFit { get; init; }

        public static Fin<Cartesian> FromBounds(SKRect bounds, Option<PhysicalAxis> reversed = default) {
            return (DomainOf(PhysicalAxis.Horizontal), DomainOf(PhysicalAxis.Vertical))
                .Apply(static (across, up) => new Cartesian(across, up)).As();

            Fin<AxisRange> DomainOf(PhysicalAxis axis) {
                float start = axis.Of(bounds.Location);
                float end = axis.End(bounds);
                return reversed.Exists(held => held == axis) ? AxisRange.Validated(end, start) : AxisRange.Validated(start, end);
            }
        }
    }

    public sealed record Track(PhysicalAxis Along, Axis Axis) : PlotPlane {
        public static Track Unit(PhysicalAxis along) => new(along, Cartesian.Unit.X);
    }

    public sealed record Polar(Axis Angle, Option<Axis> Radius) : PlotPlane {
        public static Polar Unit { get; } = new(new Axis.Continuous(AxisRange.Unit, Scale.Free with { Curve = new ScaleCurve.Periodic(1d) }), Some(Cartesian.Unit.Y));

        internal override void Projected(Span<Vector2> fractions)
            => fractions.Projected(Length(PhysicalAxis.Vertical), static (half, at) => {
                (float sine, float cosine) = float.SinCosPi(2f * at.X);
                return new Vector2(half) + half * at.Y * new Vector2(cosine, sine);
            });

        internal override void Unprojected(Span<Vector2> square) {
            square.Projected(Length(PhysicalAxis.Vertical), static (half, at) => {
                Vector2 ray = at - new Vector2(half);
                float turn = half * float.Atan2Pi(ray.Y, ray.X);
                return new Vector2(turn - float.Floor(turn), 2f * ray.Length());
            });
            Valued(square);
        }

        internal override void GridLine(SKPathBuilder path, PlotFrame frame, Pen pen, PhysicalAxis held, float at, AxisRange across)
            => held.Switch((Path: path, Frame: frame, At: at, Across: across),
                horizontal: static ray => {
                    ray.Path.MoveTo(ray.Frame.Projected(new Vector2(ray.At, ray.Across.From)));
                    ray.Path.LineTo(ray.Frame.Projected(new Vector2(ray.At, ray.Across.To)));
                },
                vertical: static radial => Some(radial.At).Filter(static value => value > 0f).Iter(value => {
                    float turn = float.RadiansToDegrees(MathF.Tau);
                    using SKPath ring = Outline.Built(builder => builder.AddArc(Oval(value), radial.Across.From * turn, radial.Across.Span * turn));
                    radial.Path.AddPath(ring, radial.Frame.Matrix);
                }));

        internal override void Enclose(SKPathBuilder path, PlotFrame frame, Pen pen, (float Low, float High)[] across, (float Low, float High)[] up) {
            if (across.Length is 0 || up.Length is 0) return;
            float turn = float.RadiansToDegrees(MathF.Tau);
            float start = across[0].Low * turn;
            float extent = across.Sum(static span => span.High - span.Low);
            float sweep = extent * turn;
            using SKPath outline = Outline.Built(builder => System.Array.ForEach(up, ring => {
                if (!(ring.High > float.Max(0f, ring.Low)) || !(extent > 0f)) return;
                if (extent >= 1f) {
                    builder.AddOval(Oval(ring.High));
                    if (ring.Low > 0f) builder.AddOval(Oval(ring.Low), SKPathDirection.CounterClockwise);
                } else {
                    builder.ArcTo(Oval(ring.High), start, sweep, forceMoveTo: true);
                    if (ring.Low > 0f) builder.ArcTo(Oval(ring.Low), start + sweep, -sweep, forceMoveTo: false);
                    else builder.LineTo(0.5f, 0.5f);
                    builder.Close();
                }
            }));
            path.AddPath(outline, frame.Matrix);
        }

        private static SKRect Oval(float radius) => SKRect.Create((1f - radius) / 2f, (1f - radius) / 2f, radius, radius);
    }

    public sealed record Mapped : PlotPlane {
        private readonly Action<Span<Vector2>> _forward;
        private readonly Action<Span<Vector2>> _inverse;
        private readonly Func<AxisRange, AxisRange, SKRect> _bounds;

        public Axis X { get; }
        public Axis Y { get; }

        internal SKRect World { get; }

        private Mapped(Axis x, Axis y, Action<Span<Vector2>> forward, Action<Span<Vector2>> inverse, Func<AxisRange, AxisRange, SKRect> bounds, SKRect world)
            => (X, Y, _forward, _inverse, _bounds, World) = (x, y, forward, inverse, bounds, world);

        [MethodShape(Name = "Placed")]
        public static Fin<Mapped> Validated(Axis x, Axis y, Func<Vector2, Vector2> place, Func<Vector2, Vector2> unplace, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(x, y, Each(place), Each(unplace), bounds);

        [MethodShape(Name = "Geographic")]
        public static Fin<Mapped> Validated(Axis longitude, Axis latitude, MathTransform projection, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(longitude, latitude, Transformed(projection), Transformed(projection.Inverse()), bounds);

        internal Option<Mapped> Rebounded(Axis x, Axis y) => Bounded(x, y, _forward, _inverse, _bounds).ToOption();

        internal override void Projected(Span<Vector2> fractions) {
            Valued(fractions);
            _forward(fractions);
            fractions.Projected(World, static (world, at) => (at - (Vector2)world.Location) / new Vector2(world.Width, world.Height));
        }

        internal override void Unprojected(Span<Vector2> square) {
            square.Projected(World, static (world, at) => (Vector2)world.Location + at * new Vector2(world.Width, world.Height));
            _inverse(square);
        }

        private static Fin<Mapped> Bounded(Axis x, Axis y, Action<Span<Vector2>> forward, Action<Span<Vector2>> inverse, Func<AxisRange, AxisRange, SKRect> bounds) {
            SKRect world = bounds(x.Domain, y.Domain);
            return Fault.Unless(float.IsFinite(world.Width) && float.IsFinite(world.Height) && world.Width > 0f && world.Height > 0f, SkiaReason.Range, world)
                .Map(_ => new Mapped(x, y, forward, inverse, bounds, world));
        }

        private static Action<Span<Vector2>> Each(Func<Vector2, Vector2> map) => points => points.Projected(map, static (project, point) => project(point));

        private static Action<Span<Vector2>> Transformed(MathTransform transform)
            => points => {
                using SpanOwner<XY> placed = SpanOwner<XY>.Allocate(points.Length);
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<Vector2, float>(points), MemoryMarshal.Cast<XY, double>(placed.Span));
                transform.Transform(placed.Span);
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<XY, double>(placed.Span), MemoryMarshal.Cast<Vector2, float>(points));
            };
    }

    public Seq<(PhysicalAxis Along, Axis Axis)> Dimensions => toSeq(PhysicalAxis.Items).Choose(along => Dimension(along).Map(axis => (Along: along, Axis: axis)));

    public Option<Factor> Aspect
        => this switch {
            Cartesian { FrameAspect: var aspect } => aspect,
            Track => None,
            Polar => Some(Factor.Unit),
            Mapped { World: var world } => Factor.Validated(world.Width / world.Height).ToOption(),
        };

    public Option<Factor> Proportion
        => Aspect || (from x in Dimension(PhysicalAxis.Horizontal)
                      from y in Dimension(PhysicalAxis.Vertical)
                      select MathF.Abs(x.Domain.Span / y.Domain.Span)).Bind(static ratio => Factor.Validated(ratio).ToOption());

    public Vector2 Center => Value(new SKPoint(0.5f, 0.5f));

    internal float Bandwidth => Ruler(PhysicalAxis.Horizontal).Bandwidth;

    internal bool Separable => this is Cartesian or Track;

    // --- [AXES]

    public Option<Axis> Dimension(PhysicalAxis along)
        => this switch {
            Cartesian { X: var x, Y: var y } => Some(along.Map(horizontal: x, vertical: y)),
            Mapped { X: var x, Y: var y } => Some(along.Map(horizontal: x, vertical: y)),
            Track { Along: var held, Axis: var axis } when held == along => Some(axis),
            Track => None,
            Polar { Angle: var angle, Radius: var radius } => along.Map(horizontal: Some(angle), vertical: radius),
        };

    public Axis Ruler(PhysicalAxis along) => Dimension(along).IfNone(Cartesian.Unit.X);

    internal float Fraction(PhysicalAxis along, float value) => Ruler(along).Fraction(value);

    public float Value(PhysicalAxis along, float fraction) => Ruler(along).Value(fraction);

    internal bool Contains(PhysicalAxis along, Option<AxisRange> band, float value) {
        Axis axis = Ruler(along);
        return axis.Contains(band.IfNone(axis.Domain), value);
    }

    internal (float Low, float High)[] Spans(PhysicalAxis along, Option<AxisRange> band) => band.Match(Some: held => Ruler(along).Spans(held.From, held.To), None: static () => [(0f, 1f)]);

    internal float Length(PhysicalAxis along)
        => this switch {
            Polar => along.Map(horizontal: MathF.PI, vertical: 0.5f),
            Cartesian or Track or Mapped => 1f,
        };

    public string Spoken(Vector2 at, QuantityFormat format) => format.Listed(Dimensions.Map(held => held.Axis.Spoken(held.Along.Of(at), format)));

    public Vector2 Constrained(Vector2 value) => Dimensions.Fold(value, static (at, held) => held.Along.With(at, held.Axis.Constrained(held.Along.Of(at))));

    internal Option<Vector2> Rotated(Vector2 value, float radians)
        => this switch {
            Polar { Angle: var angle } => Some(value with { X = angle.Constrained(value.X + radians / MathF.Tau * angle.Domain.Span) }),
            Cartesian or Track or Mapped => None,
        };

    public UnitPoint ReadoutAlign(Vector2 data)
        => this switch {
            Track track => track.Along.Switch(
                track.Axis.Fraction(track.Along.Of(data)),
                horizontal: static fraction => fraction < 0.5f ? UnitPoint.Trailing : UnitPoint.Leading,
                vertical: static fraction => fraction < 0.5f ? UnitPoint.Top : UnitPoint.Bottom),
            Cartesian or Polar or Mapped => ProjectedUnit(data).X < 0.5f ? UnitPoint.TopTrailing : UnitPoint.Start,
        };

    // --- [DOMAINS]

    public Option<PlotPlane> Shifted(Vector2 delta) => Over((along, axis) => axis.Domain.Shifted(along.Of(delta)).Bind(axis.WithDomain));

    public Option<PlotPlane> Scaled(Vector2 from, Vector2 to, Vector2 factors) => Over((along, axis) => axis.Domain.Scaled(along.Of(from), along.Of(to), along.Of(factors)).Bind(axis.WithDomain));

    public Option<PlotPlane> WithDomain(PhysicalAxis along, AxisRange domain) => Over((held, axis) => held == along ? axis.WithDomain(domain) : Some(axis));

    public Option<PlotPlane> WithBounds(SKRect bounds, Option<Factor> aspect = default) {
        SKRect box = bounds.Standardized;
        Vector2 middle = new(box.MidX, box.MidY);
        Vector2 size = new(box.Width, box.Height);
        Vector2 extent = aspect.Fold(size, static (given, ratio) => Vector2.Max(given, new Vector2(given.Y * (float)ratio, given.X / (float)ratio)));
        return Over((along, axis) => {
            float center = along.Of(middle);
            float half = float.CopySign(along.Of(extent) / 2f, axis.Domain.Span);
            return AxisRange.Validated(center - half, center + half).ToOption().Bind(axis.WithDomain);
        });
    }

    public Option<PlotPlane> Toward(PlotPlane to, float progress)
        => to.Over((along, _) => Dimension(along)).Filter(same => same == this).Bind(_ => Over((along, axis) => to.Dimension(along).Bind(other => axis.Toward(other, progress))));

    public float Distance(PlotPlane to) => Dimensions.Choose(held => to.Dimension(held.Along).Map(held.Axis.Distance)).Fold(0f, float.Hypot);

    internal Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map)
        => this switch {
            Cartesian cartesian => from across in map(PhysicalAxis.Horizontal, cartesian.X)
                                   from up in map(PhysicalAxis.Vertical, cartesian.Y)
                                   select (PlotPlane)(cartesian with { X = across, Y = up }),
            Track track => map(track.Along, track.Axis).Map(axis => (PlotPlane)(track with { Axis = axis })),
            Polar { Angle: var angle, Radius: var radius } => from turned in map(PhysicalAxis.Horizontal, angle)
                                                              from reached in radius.Traverse(held => map(PhysicalAxis.Vertical, held)).As()
                                                              select (PlotPlane)new Polar(turned, reached),
            Mapped mapped => from across in map(PhysicalAxis.Horizontal, mapped.X)
                             from up in map(PhysicalAxis.Vertical, mapped.Y)
                             from rebounded in mapped.Rebounded(across, up)
                             select (PlotPlane)rebounded,
        };

    // --- [PROJECTION]

    public PlotFrame In(SKRect content) {
        Option<(ImageFit Fit, SKSize Source)> fit = this is Cartesian cartesian ? cartesian.FrameFit : None;
        SKRect box = fit.Map(held => held.Fit.Fitted(content, held.Source))
            .IfNone(() => Aspect.Map(ratio => ImageFit.Contain.Fitted(content, new SKSize((float)ratio, 1f))).IfNone(content));
        return new PlotFrame(this, SkiaMatrices.ScaleTranslation(box.Width, -box.Height, box.Left, box.Bottom));
    }

    public Vector2 Value(SKPoint square) {
        Span<Vector2> at = [square];
        Unprojected(at);
        return at[0];
    }

    public Vector2 ProjectedUnit(Vector2 data) {
        Span<Vector2> point = [data];
        Wrapped(point);
        Projected(point);
        return point[0];
    }

    internal virtual void Projected(Span<Vector2> fractions) { }

    internal virtual void Unprojected(Span<Vector2> square) => Valued(square);

    internal void Wrapped(Span<Vector2> values) => OnAxes(values, static (axis, lane) => axis.Wrapped(axis.Fractions(lane)));

    internal Vector2[] Wrapped(Seq<Vector2> values) {
        Vector2[] fractions = [.. values];
        Wrapped(fractions.AsSpan());
        return fractions;
    }

    internal Vector2[] Fractions(Vector2[] values) {
        OnAxes(values, static (axis, lane) => axis.Fractions(lane));
        return values;
    }

    public Seq<Vector2> Valued(Vector2[] fractions) {
        Valued(fractions.AsSpan());
        return toSeq(fractions);
    }

    private protected void Valued(Span<Vector2> fractions) => OnAxes(fractions, static (axis, lane) => axis.Values(lane));

    private void OnAxes(Span<Vector2> points, Action<Axis, Span<float>> map) {
        if (points.IsEmpty) return;
        using SpanOwner<float> rented = SpanOwner<float>.Allocate(points.Length > Axis.Pocket ? points.Length : 0);
        Span<float> room = points.Length > Axis.Pocket ? rented.Span : stackalloc float[Axis.Pocket];
        OnAxis(PhysicalAxis.Horizontal, points, room[..points.Length], map);
        OnAxis(PhysicalAxis.Vertical, points, room[..points.Length], map);
    }

    private void OnAxis(PhysicalAxis along, Span<Vector2> points, Span<float> lane, Action<Axis, Span<float>> map) {
        RefEnumerable<float> held = RefEnumerable<float>.DangerousCreate(
            ref Unsafe.Add(ref MemoryMarshal.GetReference(MemoryMarshal.Cast<Vector2, float>(points)), along.Key), points.Length, 2);
        held.CopyTo(lane);
        map(Ruler(along), lane);
        held.TryCopyFrom(lane);
    }

    // --- [DRAWING]

    internal virtual void GridLine(SKPathBuilder path, PlotFrame frame, Pen pen, PhysicalAxis held, float at, AxisRange across) {
        (Vector2 from, Vector2 to) = (held.With(new Vector2(across.From), at), held.With(new Vector2(across.To), at));
        if (Separable) {
            (SKPoint start, SKPoint end) = pen.Snapped(frame.Projected(from), frame.Projected(to));
            path.MoveTo(start);
            path.LineTo(end);
        } else Interpolation.Linear.Edges(path, frame.Walked([from, to], closed: false, pen), Interpolation.Chords, closed: false);
    }

    internal virtual void Enclose(SKPathBuilder path, PlotFrame frame, Pen pen, (float Low, float High)[] across, (float Low, float High)[] up)
        => System.Array.ForEach(across, x => System.Array.ForEach(up, y => {
            if (Separable) {
                Span<SKPoint> ring = [new(x.Low, y.Low), new(x.High, y.Low), new(x.High, y.High), new(x.Low, y.High)];
                frame.Matrix.MapPoints(ring, ring);
                ring.Projected(pen, static (held, at) => held.Snapped(at));
                path.AddPoly(ring, close: true);
            } else Interpolation.Linear.Edges(path, frame.Walked([new(x.Low, y.Low), new(x.High, y.Low), new(x.High, y.High), new(x.Low, y.High)],
                closed: true, pen), Interpolation.Chords, closed: true);
        }));
}

public sealed record PlotFrame {
    private readonly Option<SKMatrix> _inverse;

    public PlotPlane Plane { get; init; }
    public SKMatrix Matrix { get; init { field = value.Canonical; _inverse = field.Inverse; } }

    internal PlotFrame(PlotPlane plane, SKMatrix matrix) => (Plane, Matrix) = (plane, matrix);

    public bool Rectilinear => Plane.Separable && Matrix is { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f };

    public SKRect Box => Matrix.MapRect(SKRect.Create(1f, 1f));

    internal bool Resolves => Plane.Dimensions.ForAll(held => held.Axis.Resolves(Pixels(held.Along)));

    public float Pixels(PhysicalAxis along) => Pixels(along, SKMatrix.Identity);

    internal float Pixels(PhysicalAxis along, SKMatrix device)
        => device.MapVector(Matrix.MapVector(along.With(Vector2.Zero, 1f))).Length * Plane.Length(along);

    // --- [TRANSFORMS]

    internal (PlotFrame Frame, SKPoint Local) Anchored(SKPoint local) {
        SKPoint origin = new(Matrix.TransX, Matrix.TransY);
        return (Translated(SKPoint.Empty - origin), local - origin);
    }

    internal PlotFrame Translated(SKPoint by) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateTranslation(by.X, by.Y)) };

    // --- [PROJECTION]

    public SKPoint Point(Vector2 value) => Map(value, wrap: true);

    public Seq<SKPoint> Points(Seq<Vector2> values) => toSeq(Placed(values));

    public SKPoint[] Placed(Seq<Vector2> values) {
        SKPoint[] placed = new SKPoint[values.Count];
        Span<Vector2> points = MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan());
        values.AsSpan().CopyTo(points);
        Plane.Wrapped(points);
        Mapped(points);
        return placed;
    }

    internal SKPoint Projected(Vector2 fractions) => Map(fractions, wrap: false);

    internal SKPoint[] Projected(Vector2[] fractions) {
        SKPoint[] placed = MemoryMarshal.Cast<Vector2, SKPoint>(fractions.AsSpan()).ToArray();
        Mapped(MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan()));
        return placed;
    }

    private SKPoint Map(Vector2 value, bool wrap) {
        Span<Vector2> point = [value];
        if (wrap) Plane.Wrapped(point);
        Mapped(point);
        return point[0];
    }

    private void Mapped(Span<Vector2> fractions) {
        Plane.Projected(fractions);
        Span<SKPoint> points = MemoryMarshal.Cast<Vector2, SKPoint>(fractions);
        Matrix.MapPoints(points, points);
    }

    internal SKPoint[] Walked(Vector2[] fractions, bool closed, Pen pen) {
        SKPoint[] knots = Projected(fractions);
        if (Plane.Separable || knots.Length < 2) return knots;
        float pixels = float.Max(Pixels(PhysicalAxis.Horizontal, pen.Device), Pixels(PhysicalAxis.Vertical, pen.Device));
        int depth = int.Clamp(int.CreateSaturating(MathF.Ceiling(MathF.Log2(pixels))), 2, -float.ILogB(float.BitIncrement(1f) - 1f));
        List<SKPoint> walked = [with(knots.Length), knots[0]];
        for (int from = 0; from < knots.Length - (closed ? 0 : 1); from++) {
            int to = (from + 1) % knots.Length;
            Bend(fractions[from], fractions[to], knots[from], knots[to], Projected(Vector2.Lerp(fractions[from], fractions[to], 0.5f)), depth);
            if (to is not 0) walked.Add(knots[to]);
        }

        return [.. walked];

        void Bend(Vector2 start, Vector2 end, SKPoint from, SKPoint to, SKPoint middle, int remaining) {
            Vector2 half = Vector2.Lerp(start, end, 0.5f);
            ReadOnlySpan<SKPoint> bends = [Projected(Vector2.Lerp(start, half, 0.5f)), middle, Projected(Vector2.Lerp(half, end, 0.5f))];
            (Vector2 origin, Vector2 span) = (pen.Device.MapPoint(from), (Vector2)pen.Device.MapPoint(to) - (Vector2)pen.Device.MapPoint(from));
            (bool flat, bool whole, bool seen) = (true, true, Figure.Placeable(from) || Figure.Placeable(to));
            foreach (SKPoint bend in bends) {
                Vector2 at = (Vector2)pen.Device.MapPoint(bend) - origin;
                float share = span == Vector2.Zero ? 0f : float.Clamp(Vector2.Dot(at, span) / span.LengthSquared(), 0f, 1f);
                (flat, whole, seen) = (flat && Vector2.DistanceSquared(at, share * span) <= 0.25f, whole && Figure.Placeable(bend), seen || Figure.Placeable(bend));
            }

            if (!flat && seen && remaining > 0 && half != start && half != end) {
                Bend(start, half, from, middle, bends[0], remaining - 1);
                walked.Add(middle);
                Bend(half, end, middle, to, bends[2], remaining - 1);
            } else if (!flat && (!whole || remaining is 0)) walked.AddRange(bends);
        }
    }

    // --- [UNPROJECTION]

    public Option<Vector2> At(SKPoint local) => Valued(local).Map(Plane.Constrained);

    public Option<Vector2> Valued(SKPoint local) => _inverse.Map(inverse => Plane.Value(inverse.MapPoint(local)));

    public Option<Seq<Vector2>> Valued(SKPoint[] local) => _inverse.Map(held => Unplaced(held, local));

    public Option<Figure.Path> Valued(Figure.Path local)
        => _inverse.Map(held => local with {
            Vertices = Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(local.Vertices.AsSpan())),
            Holes = local.Holes.Map(hole => Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(hole.AsSpan()))).Strict(),
            Straight = true,
        });

    private Seq<Vector2> Unplaced(SKMatrix inverse, ReadOnlySpan<SKPoint> local) {
        Vector2[] square = new Vector2[local.Length];
        inverse.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
        Plane.Unprojected(square);
        return toSeq(square);
    }

    internal bool Contains(SKPoint local, Option<AxisRange> across, Option<AxisRange> up)
        => Valued(local).Exists(at => Plane.Contains(PhysicalAxis.Horizontal, across, at.X) && Plane.Contains(PhysicalAxis.Vertical, up, at.Y));

    internal Option<Vector2> Delta(SKPoint origin, SKPoint target)
        => from start in Valued(origin)
           from end in Valued(target)
           select Plane.Dimensions.Fold(Vector2.Zero, (travel, held) => held.Along.With(travel, held.Axis.Delta(held.Along.Of(start), held.Along.Of(end))));

    public Fin<Seq<Figure>> Dimensioned(Vector2 start, Vector2 end, float offset, Vector2 tick, float extension, Seq<Span> text) {
        (Vector2 origin, Vector2 target) = (Point(start), Point(end));
        float length = Vector2.Distance(origin, target);
        Vector2 tangent = (target - origin) / length;
        Vector2 normal = new(-tangent.Y, tangent.X);
        (Vector2 left, Vector2 right, Vector2 stroke, Vector2 overhang) = (origin + offset * normal, target + offset * normal, tick.X * tangent + tick.Y * normal, tangent * extension);
        return from valid in Fault.Unless(length is > 0f and < float.PositiveInfinity && Figure.Placeable(tick)
                   && float.IsFinite(offset) && extension is >= 0f and < float.PositiveInfinity, SkiaReason.Range, (start, end, offset, tick, extension))
               from points in Valued([left - overhang, right + overhang, origin, left, target, right, left - stroke, left + stroke, right - stroke, right + stroke])
                   .Filter(static values => values.ForAll(Figure.Placeable)).ToFin(Fault.Of(SkiaReason.Unfit, (start, end)))
               let lines = toSeq(points.Chunk(2)).Map(static pair => new Figure.Path(toSeq(pair))).Strict()
               select (Seq<Figure>)[.. lines, new Figure.Label(lines[0], text)];
    }

    // --- [BOUNDS]

    public SKRect Clamped(SKRect rect) {
        SKRect box = Box.Standardized;
        SKRect item = rect.Standardized;
        Vector2 size = Vector2.Min(new Vector2(item.Width, item.Height), new Vector2(box.Width, box.Height));
        Vector2 low = box.Location;
        Vector2 high = Vector2.Max(low, new Vector2(box.Right, box.Bottom) - size);
        return SKRect.Create(Vector2.Clamp(item.Location, low, high), new SKSize(size.X, size.Y));
    }

    // --- [STEPS]

    internal int Sign(PhysicalAxis along) => along.Map(horizontal: MathF.Sign(Matrix.ScaleX), vertical: MathF.Sign(Matrix.ScaleY));

    internal int Sign(Bearing toward) => toward.Sign * Sign(toward.Along);

    internal Vector2 Stepped(Vector2 held, PhysicalAxis along, int steps, float least)
        => Free(along).Map(free => free.Along.With(held, free.Axis.Snapped(free.Along.Of(held), steps, least / Pixels(free.Along)))).IfNone(held);

    internal Vector2 Ended(Vector2 held, PhysicalAxis along, int sign) => Free(along).Map(free => free.Along.With(held, sign > 0 ? free.Axis.Domain.To : free.Axis.Domain.From)).IfNone(held);

    private Option<(PhysicalAxis Along, Axis Axis)> Free(PhysicalAxis along) => Plane.Dimensions.Find(held => held.Along == along) | Plane.Dimensions.Head;

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach) {
        SKPoint position = Point(raw);
        return toSeq(Points(detents)
            .Map((at, index) => (Index: index, Distance: double.Hypot((double)at.X - position.X, (double)at.Y - position.Y)))
            .Filter(detent => double.IsFinite(detent.Distance) && detent.Distance <= reach)
            .OrderBy(static detent => detent.Distance)).Head.Map(static detent => detent.Index);
    }
}

internal sealed record Pen(float Stroke, float Spacing) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    public static Pen Hit { get; } = new(0f, 0f);

    public float Icon { get; init; }
    public SKMatrix Device { get; init { field = value.Canonical; _inverse = field.Inverse; } } = SKMatrix.Identity;

    internal float Density => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint local) => _inverse.Map(inverse => inverse.MapPoint(Vector2.Round(Device.MapPoint(local), MidpointRounding.ToEven))).IfNone(local);

    internal (SKPoint From, SKPoint To) Snapped(SKPoint from, SKPoint to)
        => _inverse.Map(inverse => {
            Vector2 start = Device.MapPoint(from);
            Vector2 end = Device.MapPoint(to);
            Vector2 shift = new(MathF.Round(Device.MapRadius(Stroke), MidpointRounding.ToEven) / 2f);
            SKPoint Snap(Vector2 device, Vector2 lanes) => inverse.MapPoint(Vector2.Lerp(device, Vector2.Round(device - shift, MidpointRounding.ToEven) + shift, lanes));
            return (start.X == end.X, start.Y == end.Y) switch {
                (true, _) => (Snap(start, Vector2.UnitX), Snap(end, Vector2.UnitX)),
                (_, true) => (Snap(start, Vector2.UnitY), Snap(end, Vector2.UnitY)),
                _ => (from, to),
            };
        }).IfNone((from, to));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Projections {
    extension<T>(Span<T> values) {
        internal Span<T> Projected<TMap>(TMap map, Func<TMap, T, T> project) {
            foreach (ref T value in values) value = project(map, value);
            return values;
        }
    }
}

internal static class SkiaMatrices {
    internal static SKMatrix ScaleTranslation(float scaleX, float scaleY, float transX, float transY)
        => new(scaleX, 0f, transX, 0f, scaleY, transY, 0f, 0f, 1f);

    extension(SKMatrix matrix) {
        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;

        internal SKMatrix Normalized
            => matrix.Persp2 is 1f ? matrix : new(
                matrix.ScaleX / matrix.Persp2, matrix.SkewX / matrix.Persp2, matrix.TransX / matrix.Persp2,
                matrix.SkewY / matrix.Persp2, matrix.ScaleY / matrix.Persp2, matrix.TransY / matrix.Persp2,
                matrix.Persp0 / matrix.Persp2, matrix.Persp1 / matrix.Persp2, 1f);

        internal SKMatrix Canonical
            => new(
                Samples.Canonical(matrix.ScaleX), Samples.Canonical(matrix.SkewX), Samples.Canonical(matrix.TransX),
                Samples.Canonical(matrix.SkewY), Samples.Canonical(matrix.ScaleY), Samples.Canonical(matrix.TransY),
                Samples.Canonical(matrix.Persp0), Samples.Canonical(matrix.Persp1), Samples.Canonical(matrix.Persp2));
    }
}
