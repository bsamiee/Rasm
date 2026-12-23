using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using ProjNet.CoordinateSystems.Transformations;
using ProjNet.Geometries;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlotChannel(Key Id, PhysicalAxis Along) {
    public Option<string> Unit { get; init; }

    public bool Compatible(PlotChannel other)
        => Id == other.Id && Along == other.Along && Axis.SameUnit(Unit, other.Unit);

    internal bool Compatible(PlotPlane plane, Option<PlotChannel> target)
        => plane.Dimension(Along).Exists(axis => target.Match(
            Some: Compatible,
            None: () => Unit.IsNone || Axis.SameUnit(Unit, axis.Unit)));
}

public closed record PlotPlane : IInterpolated<PlotPlane> {
    public sealed record Cartesian(Axis X, Axis Y) : PlotPlane {
        public static Cartesian Unit { get; } = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(AxisRange.Unit));

        public Option<Factor> FrameAspect { get; init; }
        public Option<(ImageFit Fit, SKSize Source)> FrameFit { get; init; }

        public static Fin<Cartesian> FromBounds(SKRect bounds, Option<PhysicalAxis> reversed = default) {
            return (DomainOf(PhysicalAxis.Horizontal), DomainOf(PhysicalAxis.Vertical))
                .Apply(static (across, up) => new Cartesian(new Axis.Linear(across), new Axis.Linear(up))).As();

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
        public static Polar Unit { get; } = new(new Axis.Periodic(AxisRange.Unit, 0, 0), Some(Cartesian.Unit.Y));

        internal override void Projected(Span<Vector2> fractions)
            => Laned(fractions, Length(PhysicalAxis.Vertical), static (half, turn, radius, sine) => {
                TensorPrimitives.Multiply(turn, 2f, turn);
                TensorPrimitives.SinCosPi(turn, sine, turn);
                TensorPrimitives.Multiply(radius, half, radius);
                TensorPrimitives.MultiplyAdd(turn, radius, half, turn);
                TensorPrimitives.MultiplyAdd(sine, radius, half, radius);
            });

        internal override void Unprojected(Span<Vector2> square) {
            Laned(square, Length(PhysicalAxis.Vertical), static (half, across, up, radius) => {
                TensorPrimitives.Subtract(across, half, across);
                TensorPrimitives.Subtract(up, half, up);
                TensorPrimitives.Hypot(across, up, radius);
                TensorPrimitives.Atan2Pi(up, across, across);
                TensorPrimitives.Multiply(across, half, across);
                TensorPrimitives.Floor(across, up);
                TensorPrimitives.Subtract(across, up, across);
                TensorPrimitives.Multiply(radius, 2f, up);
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
            Laned(fractions, World, static (world, across, up, _) => {
                TensorPrimitives.Subtract(across, world.Left, across);
                TensorPrimitives.Divide(across, world.Width, across);
                TensorPrimitives.Subtract(up, world.Top, up);
                TensorPrimitives.Divide(up, world.Height, up);
            });
        }

        internal override void Unprojected(Span<Vector2> square) {
            Span<SKPoint> points = MemoryMarshal.Cast<Vector2, SKPoint>(square);
            SkiaMatrices.ScaleTranslation(World.Width, World.Height, World.Left, World.Top).MapPoints(points, points);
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

    internal Axis Ruler(PhysicalAxis along) => Dimension(along).IfNone(Cartesian.Unit.X);

    internal float Fraction(PhysicalAxis along, float value) => Ruler(along).Fraction(value);

    internal float Value(PhysicalAxis along, float fraction) => Ruler(along).Value(fraction);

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

    public string Spoken(Vector2 at, QuantityFormat format) => format.Culture.TextInfo.Listed(Dimensions.Map(held => held.Axis.Spoken(held.Along.Of(at), format)));

    public bool Compatible(PlotPlane other, PhysicalAxis along)
        => Dimension(along).Exists(left => other.Dimension(along).Exists(left.Compatible));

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

    internal Seq<Vector2> Valued(Vector2[] fractions) {
        Valued(fractions.AsSpan());
        return toSeq(fractions);
    }

    private protected void Valued(Span<Vector2> fractions) => OnAxes(fractions, static (axis, lane) => axis.Values(lane));

    private void OnAxes(Span<Vector2> points, Action<Axis, Span<float>> map)
        => Laned(points, (Plane: this, Map: map), static (state, across, up, _) => {
            state.Map(state.Plane.Ruler(PhysicalAxis.Horizontal), across);
            state.Map(state.Plane.Ruler(PhysicalAxis.Vertical), up);
        });

    private protected static void Laned<T>(Span<Vector2> points, T state, Action<T, Span<float>, Span<float>, Span<float>> map) {
        if (points.IsEmpty) return;
        int count = points.Length;
        using SpanOwner<float> rented = SpanOwner<float>.Allocate(count > Axis.Pocket ? 3 * count : 0);
        Span<float> room = count > Axis.Pocket ? rented.Span : stackalloc float[3 * Axis.Pocket];
        RefEnumerable<float> x = Lane(points, PhysicalAxis.Horizontal);
        RefEnumerable<float> y = Lane(points, PhysicalAxis.Vertical);
        Span<float> across = room[..count];
        Span<float> up = room.Slice(count, count);
        x.CopyTo(across);
        y.CopyTo(up);
        map(state, across, up, room.Slice(2 * count, count));
        x.TryCopyFrom(across);
        y.TryCopyFrom(up);
    }

    private static RefEnumerable<float> Lane(Span<Vector2> points, PhysicalAxis along)
        => RefEnumerable<float>.DangerousCreate(ref Unsafe.Add(ref MemoryMarshal.GetReference(MemoryMarshal.Cast<Vector2, float>(points)), along.Key), points.Length, 2);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Projections {
    extension<T>(Span<T> values) {
        internal Span<T> Projected<TMap>(TMap map, Func<TMap, T, T> project) {
            foreach (ref T value in values) value = project(map, value);
            return values;
        }
    }
}
