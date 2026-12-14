using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using ProjNet.CoordinateSystems.Transformations;
using ProjNet.Geometries;
using Rasm.UI.Motion;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PlaneAxis(PhysicalAxis Along, Axis Axis);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PlotPlane : IInterpolated<PlotPlane> {
    public abstract Option<Axis> Dimension(PhysicalAxis along);

    public Seq<PlaneAxis> Dimensions => toSeq(PhysicalAxis.Items).Choose(along => Dimension(along).Map(axis => new PlaneAxis(along, axis)));

    public virtual Option<Factor> Aspect => None;

    public Option<Factor> Proportion
        => Aspect || (from x in Dimension(PhysicalAxis.Horizontal)
                      from y in Dimension(PhysicalAxis.Vertical)
                      from ratio in Factor.Validated(MathF.Abs(x.Domain.Span / y.Domain.Span)).ToOption()
                      select ratio);

    public Vector2 Center => Value(new SKPoint(0.5f, 0.5f));

    public PlotFrame In(SKRect content)
        => Aspect.Match(Some: ratio => content.AspectFit(new SKSize((float)ratio, 1f)), None: () => content) switch {
            var box => new PlotFrame(this, SKMatrix.CreateScaleTranslation(box.Width, -box.Height, box.Left, box.Bottom)),
        };

    public Vector2 Value(SKPoint square) {
        Span<Vector2> at = [square];
        Unprojected(at);
        return at[0];
    }

    public string Spoken(Vector2 at, CultureInfo culture) => culture.TextInfo.Listed(Dimensions.Map(held => held.Axis.Spoken(held.Along.Of(at), culture)));

    public Option<PlotPlane> Shifted(Vector2 delta) => Over((along, axis) => axis.Domain.Shifted(along.Of(delta)).Bind(axis.WithDomain));

    public Option<PlotPlane> Scaled(Vector2 from, Vector2 to, Vector2 factors) => Over((along, axis) => axis.Domain.Scaled(along.Of(from), along.Of(to), along.Of(factors)).Bind(axis.WithDomain));

    public Option<PlotPlane> WithDomain(PhysicalAxis along, AxisRange domain) => Over((held, axis) => held == along ? axis.WithDomain(domain) : Some(axis));

    public Option<PlotPlane> Toward(PlotPlane to, float progress)
        => to.Over((along, _) => Dimension(along)).Filter(same => same == this).Bind(_ => Over((along, axis) => to.Dimension(along).Bind(other => axis.Toward(other, progress))));

    public float Distance(PlotPlane to) => toSeq(PhysicalAxis.Items).Choose(along => from axis in Dimension(along) from other in to.Dimension(along) select axis.Distance(other)).Fold(0f, float.Hypot);

    internal float Bandwidth => Ruler(PhysicalAxis.Horizontal).Bandwidth;

    internal virtual bool Separable => true;

    internal Axis Ruler(PhysicalAxis along) => Dimension(along).IfNone(Cartesian.Unit.X);

    internal Vector2 Constrained(Vector2 value) => Dimensions.Fold(value, static (at, held) => held.Along.With(at, held.Axis.Constrained(held.Along.Of(at))));

    internal virtual Option<Vector2> Rotated(Vector2 value, float radians) => None;

    internal virtual void Projected(Span<Vector2> fractions) { }

    internal virtual void Unprojected(Span<Vector2> square) => Valued(square);

    internal void Wrapped(Span<Vector2> values)
        => Laned(values, static (plane, across, up, _) => {
            plane.Ruler(PhysicalAxis.Horizontal).Wrapped(plane.Ruler(PhysicalAxis.Horizontal).Fractions(across));
            plane.Ruler(PhysicalAxis.Vertical).Wrapped(plane.Ruler(PhysicalAxis.Vertical).Fractions(up));
        });

    internal Vector2[] Wrapped(Seq<Vector2> values) {
        Vector2[] fractions = [.. values];
        Wrapped(fractions.AsSpan());
        return fractions;
    }

    internal Vector2[] Fractions(Vector2[] values) {
        Laned(values, static (plane, across, up, _) => {
            plane.Ruler(PhysicalAxis.Horizontal).Fractions(across);
            plane.Ruler(PhysicalAxis.Vertical).Fractions(up);
        });
        return values;
    }

    internal Vector2[] Valued(Vector2[] fractions) {
        Valued(fractions.AsSpan());
        return fractions;
    }

    internal virtual float Length(PhysicalAxis along) => 1f;

    internal virtual void GridLine(SKPathBuilder path, PlotFrame frame, Pen pen, PhysicalAxis held, float at) {
        (SKPoint from, SKPoint to) = pen.Snapped(frame.Matrix.MapPoint(held.With(Vector2.Zero, at)), frame.Matrix.MapPoint(held.With(Vector2.One, at)));
        path.MoveTo(from);
        path.LineTo(to);
    }

    internal virtual void Enclose(SKPathBuilder path, PlotFrame frame, Pen pen, (float Low, float High)[] across, (float Low, float High)[] up)
        => System.Array.ForEach(across, x => System.Array.ForEach(up, y => {
            SKRect cell = frame.Matrix.MapRect(new SKRect(x.Low, y.Low, x.High, y.High));
            SKPoint low = pen.Snapped(cell.Location);
            SKPoint high = pen.Snapped(new SKPoint(cell.Right, cell.Bottom));
            path.AddRect(new SKRect(low.X, low.Y, high.X, high.Y));
        }));

    internal float Fraction(PhysicalAxis along, float value) => Ruler(along).Fraction(value);

    internal float Value(PhysicalAxis along, float fraction) => Ruler(along).Value(fraction);

    internal bool Contains(PhysicalAxis along, Option<AxisRange> band, float value) => Ruler(along) switch { var axis => axis.Contains(band.IfNone(axis.Domain), value) };

    internal (float Low, float High)[] Spans(PhysicalAxis along, Option<AxisRange> band)
        => band.Match(Some: held => Ruler(along).Spans(held.From, held.To), None: static () => [(0f, 1f)]);

    internal static Vector2[] Densified(Vector2[] fractions, bool closed, int density)
        => [.. Enumerable.Range(0, closed ? fractions.Length : fractions.Length - 1).SelectMany(index => {
            (Vector2 from, Vector2 to) = (fractions[index], fractions[(index + 1) % fractions.Length]);
            int steps = int.Max(1, int.CreateSaturating(MathF.Ceiling(MathF.Abs(float.MaxMagnitude(to.X - from.X, to.Y - from.Y)) * density)));
            return Enumerable.Range(0, steps).Select(step => Vector2.Lerp(from, to, step / (float)steps));
        }), .. closed ? [] : fractions.AsSpan(fractions.Length - 1)];

    private protected abstract Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map);

    private protected void Valued(Span<Vector2> fractions)
        => Laned(fractions, static (plane, across, up, _) => {
            plane.Ruler(PhysicalAxis.Horizontal).Values(across);
            plane.Ruler(PhysicalAxis.Vertical).Values(up);
        });

    private protected void Laned(Span<Vector2> points, Action<PlotPlane, Span<float>, Span<float>, Span<float>> map) {
        int count = points.Length;
        using SpanOwner<float> rented = SpanOwner<float>.Allocate(count > Axis.Pocket ? 3 * count : 0);
        Span<float> room = count > Axis.Pocket ? rented.Span : stackalloc float[3 * Axis.Pocket];
        Lane(points, PhysicalAxis.Horizontal).CopyTo(room[..count]);
        Lane(points, PhysicalAxis.Vertical).CopyTo(room.Slice(count, count));
        map(this, room[..count], room.Slice(count, count), room.Slice(2 * count, count));
        room[..count].CopyTo(Lane(points, PhysicalAxis.Horizontal));
        room.Slice(count, count).CopyTo(Lane(points, PhysicalAxis.Vertical));
    }

    internal static RefEnumerable<float> Lane(Span<Vector2> points, PhysicalAxis along)
        => RefEnumerable<float>.DangerousCreate(ref Unsafe.Add(ref MemoryMarshal.GetReference(MemoryMarshal.Cast<Vector2, float>(points)), along.Map(horizontal: 0, vertical: 1)), points.Length, 2);

    public sealed record Cartesian(Axis X, Axis Y) : PlotPlane {
        public static Cartesian Unit { get; } = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(AxisRange.Unit));

        public override Option<Axis> Dimension(PhysicalAxis along) => Some(along.Map(horizontal: X, vertical: Y));

        private protected override Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map)
            => from x in map(PhysicalAxis.Horizontal, X)
               from y in map(PhysicalAxis.Vertical, Y)
               select (PlotPlane)new Cartesian(x, y);
    }

    public sealed record Track(PhysicalAxis Along, Axis Axis) : PlotPlane {
        public static Track Unit(PhysicalAxis along) => new(along, new Axis.Linear(AxisRange.Unit));

        public override Option<Axis> Dimension(PhysicalAxis along) => along == Along ? Some(Axis) : None;

        private protected override Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map) => map(Along, Axis).Map(axis => (PlotPlane)(this with { Axis = axis }));
    }

    public sealed record Polar(Axis Angle, Option<Axis> Radius) : PlotPlane {
        public override Option<Factor> Aspect => Some(Factor.Unit);

        public override Option<Axis> Dimension(PhysicalAxis along) => along.Map(horizontal: Some(Angle), vertical: Radius);

        internal override bool Separable => false;

        internal override Option<Vector2> Rotated(Vector2 value, float radians) => Some(value with { X = Angle.Constrained(value.X + radians / MathF.Tau * Angle.Domain.Span) });

        internal override void Projected(Span<Vector2> fractions)
            => Laned(fractions, static (_, turn, radius, sine) => {
                TensorPrimitives.Multiply(turn, 2f, turn);
                TensorPrimitives.SinPi(turn, sine);
                TensorPrimitives.CosPi(turn, turn);
                TensorPrimitives.Multiply(radius, 0.5f, radius);
                TensorPrimitives.MultiplyAdd(turn, radius, 0.5f, turn);
                TensorPrimitives.MultiplyAdd(sine, radius, 0.5f, radius);
            });

        internal override void Unprojected(Span<Vector2> square) {
            Laned(square, static (_, across, up, radius) => {
                TensorPrimitives.Subtract(across, 0.5f, across);
                TensorPrimitives.Subtract(up, 0.5f, up);
                TensorPrimitives.Hypot(across, up, radius);
                TensorPrimitives.Atan2Pi(up, across, across);
                TensorPrimitives.Multiply(across, 0.5f, across);
                TensorPrimitives.Floor(across, up);
                TensorPrimitives.Subtract(across, up, across);
                TensorPrimitives.Multiply(radius, 2f, up);
            });
            Valued(square);
        }

        internal override float Length(PhysicalAxis along) => along.Map(horizontal: MathF.PI, vertical: 0.5f);

        internal override void GridLine(SKPathBuilder path, PlotFrame frame, Pen pen, PhysicalAxis held, float at)
            => held.Switch(
                (Path: path, Center: frame.Projected(Vector2.Zero), Rim: frame.Projected(new Vector2(at, 1f)), Radius: Half(frame) * at),
                horizontal: static ray => {
                    ray.Path.MoveTo(ray.Center);
                    ray.Path.LineTo(ray.Rim);
                },
                vertical: static ring => ring.Path.AddCircle(ring.Center.X, ring.Center.Y, ring.Radius));

        internal override void Enclose(SKPathBuilder path, PlotFrame frame, Pen pen, (float Low, float High)[] across, (float Low, float High)[] up) {
            SKPoint center = frame.Projected(Vector2.Zero);
            float half = Half(frame);
            float turn = MathF.CopySign(360f, frame.Matrix.ScaleX * frame.Matrix.ScaleY);
            float extent = across.Sum(static span => span.High - span.Low);
            (float start, float sweep) = (across is [var first, ..] ? first.Low * turn : 0f, extent * turn);
            bool rings = extent >= 1f;
            path.FillType = rings && up.Length > 0 ? SKPathFillType.EvenOdd : path.FillType;
            System.Array.ForEach(up, rings ? Ring : Wedge);

            void Ring((float Low, float High) ring)
                => System.Array.ForEach(System.Array.FindAll([ring.High, ring.Low], static radius => radius > 0f), radius => path.AddCircle(center.X, center.Y, half * radius));

            void Wedge((float Low, float High) ring) {
                path.ArcTo(Oval(center, half * float.Max(0f, ring.High)), start, sweep, forceMoveTo: true);
                path.ArcTo(Oval(center, half * float.Max(0f, ring.Low)), start + sweep, -sweep, forceMoveTo: false);
                path.Close();
            }
        }

        private protected override Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map)
            => from angle in map(PhysicalAxis.Horizontal, Angle)
               from radius in Radius.Traverse(held => map(PhysicalAxis.Vertical, held)).As()
               select (PlotPlane)new Polar(angle, radius);

        private static float Half(PlotFrame frame) => MathF.Abs(frame.Matrix.ScaleX) / 2f;

        private static SKRect Oval(SKPoint center, float radius) => SKRect.Create(center.X - radius, center.Y - radius, 2f * radius, 2f * radius);
    }

    public sealed record Mapped : PlotPlane {
        private readonly Action<Span<Vector2>> _forward;
        private readonly Action<Span<Vector2>> _inverse;
        private readonly Func<AxisRange, AxisRange, SKRect> _bounds;
        private readonly SKRect _world;

        private Mapped(Axis x, Axis y, Action<Span<Vector2>> forward, Action<Span<Vector2>> inverse, Func<AxisRange, AxisRange, SKRect> bounds, SKRect world)
            => (X, Y, _forward, _inverse, _bounds, _world) = (x, y, forward, inverse, bounds, world);

        public Axis X { get; }
        public Axis Y { get; }

        public override Option<Factor> Aspect => Factor.Validated(_world.Width / _world.Height).ToOption();

        public override Option<Axis> Dimension(PhysicalAxis along) => Some(along.Map(horizontal: X, vertical: Y));

        public static Fin<Mapped> Validated(Axis x, Axis y, Func<Vector2, Vector2> place, Func<Vector2, Vector2> unplace, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(x, y, Each(place), Each(unplace), bounds);

        public static Fin<Mapped> Validated(Axis longitude, Axis latitude, MathTransform projection, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(longitude, latitude, Transformed(projection), Transformed(projection.Inverse()), bounds);

        internal override bool Separable => false;

        internal override void Projected(Span<Vector2> fractions) {
            Valued(fractions);
            _forward(fractions);
            Laned(fractions, (_, across, up, _) => {
                TensorPrimitives.Subtract(across, _world.Left, across);
                TensorPrimitives.Divide(across, _world.Width, across);
                TensorPrimitives.Subtract(up, _world.Top, up);
                TensorPrimitives.Divide(up, _world.Height, up);
            });
        }

        internal override void Unprojected(Span<Vector2> square) {
            Laned(square, (_, across, up, _) => {
                TensorPrimitives.Multiply(across, _world.Width, across);
                TensorPrimitives.Add(across, _world.Left, across);
                TensorPrimitives.Multiply(up, _world.Height, up);
                TensorPrimitives.Add(up, _world.Top, up);
            });
            _inverse(square);
        }

        internal override void GridLine(SKPathBuilder path, PlotFrame frame, Pen pen, PhysicalAxis held, float at)
            => path.AddPoly(frame.Walked([held.With(Vector2.Zero, at), held.With(Vector2.One, at)], closed: false, pen), close: false);

        internal override void Enclose(SKPathBuilder path, PlotFrame frame, Pen pen, (float Low, float High)[] across, (float Low, float High)[] up)
            => System.Array.ForEach(across, x => System.Array.ForEach(up, y =>
                path.AddPoly(frame.Walked([new(x.Low, y.Low), new(x.High, y.Low), new(x.High, y.High), new(x.Low, y.High)], closed: true, pen), close: true)));

        private protected override Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map)
            => from x in map(PhysicalAxis.Horizontal, X)
               from y in map(PhysicalAxis.Vertical, Y)
               from mapped in Bounded(x, y, _forward, _inverse, _bounds).ToOption()
               select (PlotPlane)mapped;

        private static Fin<Mapped> Bounded(Axis x, Axis y, Action<Span<Vector2>> forward, Action<Span<Vector2>> inverse, Func<AxisRange, AxisRange, SKRect> bounds)
            => bounds(x.Domain, y.Domain) switch {
                var world => Fault.Unless(float.IsFinite(world.Width) && float.IsFinite(world.Height) && world.Width > 0f && world.Height > 0f, UIReason.Range, world)
                    .Map(_ => new Mapped(x, y, forward, inverse, bounds, world)),
            };

        private static Action<Span<Vector2>> Each(Func<Vector2, Vector2> map) => points => System.Array.ConvertAll(points.ToArray(), map.Invoke).CopyTo(points);

        private static Action<Span<Vector2>> Transformed(MathTransform transform)
            => points => {
                using SpanOwner<XY> placed = SpanOwner<XY>.Allocate(points.Length);
                TensorPrimitives.ConvertTruncating<float, double>(MemoryMarshal.Cast<Vector2, float>(points), MemoryMarshal.Cast<XY, double>(placed.Span));
                transform.Transform(placed.Span);
                TensorPrimitives.ConvertTruncating<double, float>(MemoryMarshal.Cast<XY, double>(placed.Span), MemoryMarshal.Cast<Vector2, float>(points));
            };
    }
}

public sealed record PlotFrame {
    private readonly Option<SKMatrix> _inverse;

    internal PlotFrame(PlotPlane plane, SKMatrix matrix) => (Plane, Matrix) = (plane, matrix);

    public PlotPlane Plane { get; init; }
    public SKMatrix Matrix { get; init { field = value; _inverse = value.Inverse; } }

    public SKPoint Point(Vector2 value) {
        Span<Vector2> at = [value];
        Plane.Wrapped(at);
        return Projected(at[0]);
    }

    public Seq<SKPoint> Points(Seq<Vector2> values) => toSeq(Placed(values));

    public Option<Vector2> At(SKPoint local) => Valued(local).Map(Plane.Constrained);

    public float Pixels(PhysicalAxis along) => MathF.Abs(along.Of(Scale)) * Plane.Length(along);

    internal SKRect Box => Matrix.MapRect(SKRect.Create(1f, 1f));

    internal bool Resolves => Plane.Dimensions.ForAll(held => held.Axis.Resolves(Pixels(held.Along)));

    internal int Sign(PhysicalAxis along) => MathF.Sign(along.Of(Scale));

    internal Option<Vector2> Delta(SKPoint origin, SKPoint target)
        => from start in Valued(origin)
           from end in Valued(target)
           select Plane.Dimensions.Fold(Vector2.Zero, (travel, held) => held.Along.With(travel, held.Axis.Delta(held.Along.Of(start), held.Along.Of(end))));

    internal Vector2 Stepped(Vector2 held, PhysicalAxis along, int steps, float least)
        => Free(along).Map(free => free.Along.With(held, free.Axis.Snapped(free.Along.Of(held), steps, least / Pixels(free.Along)))).IfNone(held);

    internal Vector2 Ended(Vector2 held, PhysicalAxis along, int sign)
        => Free(along).Map(free => free.Along.With(held, sign > 0 ? free.Axis.Domain.To : free.Axis.Domain.From)).IfNone(held);

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach) => Closest(detents.AsSpan(), Point(raw), None).Filter(held => held.Apart <= reach).Map(static held => held.Index);

    internal Option<(int Index, float Apart)> Closest(ReadOnlySpan<Vector2> values, SKPoint local, Option<PhysicalAxis> along) {
        int count = values.Length;
        Vector2 measured = along.Map(static axis => axis.With(Vector2.Zero, 1f)).IfNone(Vector2.One);
        using SpanOwner<Vector2> placed = SpanOwner<Vector2>.Allocate(count);
        using SpanOwner<float> lanes = SpanOwner<float>.Allocate(2 * count);
        Span<float> apart = lanes.Span[..count];
        Span<float> up = lanes.Span[count..];
        values.CopyTo(placed.Span);
        Plane.Wrapped(placed.Span);
        Mapped(placed.Span, Matrix.PostConcat(SKMatrix.CreateTranslation(-local.X, -local.Y)).PostConcat(SKMatrix.CreateScale(measured.X, measured.Y)));
        PlotPlane.Lane(placed.Span, PhysicalAxis.Horizontal).CopyTo(apart);
        PlotPlane.Lane(placed.Span, PhysicalAxis.Vertical).CopyTo(up);
        TensorPrimitives.Hypot(apart, up, apart);
        TensorPrimitives.MinNumber(apart, float.PositiveInfinity, apart);
        return TensorPrimitives.IndexOfMin<float>(apart) switch {
            >= 0 and var index when float.IsFinite(apart[index]) => (index, apart[index]),
            _ => None,
        };
    }

    internal PlotFrame Translated(SKPoint by) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateTranslation(by.X, by.Y)) };

    internal SKPoint[] Placed(Seq<Vector2> values) {
        SKPoint[] placed = new SKPoint[values.Count];
        Span<Vector2> points = MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan());
        values.AsSpan().CopyTo(points);
        Plane.Wrapped(points);
        Mapped(points, Matrix);
        return placed;
    }

    internal SKPoint Projected(Vector2 fractions) {
        Span<Vector2> at = [fractions];
        Plane.Projected(at);
        return Matrix.MapPoint(at[0]);
    }

    internal SKPoint[] Projected(Vector2[] fractions) {
        SKPoint[] placed = MemoryMarshal.Cast<Vector2, SKPoint>(fractions.AsSpan()).ToArray();
        Mapped(MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan()), Matrix);
        return placed;
    }

    private void Mapped(Span<Vector2> fractions, SKMatrix matrix) {
        Plane.Projected(fractions);
        matrix.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(fractions), MemoryMarshal.Cast<Vector2, SKPoint>(fractions));
    }

    internal int Density(Pen pen) => int.Max(2, int.CreateSaturating(MathF.Ceiling(MathF.Abs(float.MaxMagnitude(Matrix.ScaleX, Matrix.ScaleY)) * pen.Density)));

    internal SKPoint[] Walked(Vector2[] fractions, bool closed, Pen pen) => Projected(Plane.Separable || fractions.Length is 0 ? fractions : PlotPlane.Densified(fractions, closed, Density(pen)));

    internal PlotFrame Near(SKPoint local, float reach)
        => (from inverse in _inverse.Filter(_ => Plane.Separable)
            from across in Plane.Dimension(PhysicalAxis.Horizontal)
            let at = inverse.MapPoint(local).X
            let margin = (reach + 1f) / MathF.Abs(Matrix.ScaleX)
            let low = float.Clamp(at - margin, 0f, 1f)
            let high = float.Clamp(at + margin, 0f, 1f)
            from shown in AxisRange.Validated(across.Value(low), across.Value(high)).ToOption()
            from plane in Plane.WithDomain(PhysicalAxis.Horizontal, shown)
            select new PlotFrame(plane, Matrix.PreConcat(SKMatrix.CreateScaleTranslation(high - low, 1f, low, 0f)))).IfNone(this);

    internal Option<Vector2> Valued(SKPoint local) => _inverse.Map(held => Plane.Value(held.MapPoint(local)));

    internal Option<Vector2[]> Valued(SKPoint[] local)
        => _inverse.Map(held => {
            Vector2[] square = new Vector2[local.Length];
            held.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
            Plane.Unprojected(square);
            return square;
        });

    internal bool Contains(SKPoint local, Option<AxisRange> across, Option<AxisRange> up)
        => Valued(local).Exists(at => Plane.Contains(PhysicalAxis.Horizontal, across, at.X) && Plane.Contains(PhysicalAxis.Vertical, up, at.Y));

    private Vector2 Scale => new(Matrix.ScaleX, Matrix.ScaleY);

    private Option<PlaneAxis> Free(PhysicalAxis along) => Plane.Dimensions.Find(held => held.Along == along) | Plane.Dimensions.Head;
}
