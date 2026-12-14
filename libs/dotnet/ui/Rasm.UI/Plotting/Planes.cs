using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using MathNet.Numerics;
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

    public Vector2 Value(SKPoint square) => Unprojected([square])[0];

    public string Spoken(Vector2 at, CultureInfo culture) => culture.TextInfo.Listed(Dimensions.Map(held => held.Axis.Spoken(held.Along.Of(at), culture)));

    public Option<PlotPlane> Shifted(Vector2 delta) => Over((along, axis) => axis.Domain.Shifted(along.Of(delta)).Bind(axis.WithDomain));

    public Option<PlotPlane> Scaled(Vector2 from, Vector2 to, Vector2 factors) => Over((along, axis) => axis.Domain.Scaled(along.Of(from), along.Of(to), along.Of(factors)).Bind(axis.WithDomain));

    public Option<PlotPlane> WithDomain(PhysicalAxis along, AxisRange domain) => Over((held, axis) => held == along ? axis.WithDomain(domain) : Some(axis));

    public Option<PlotPlane> Toward(PlotPlane to, float progress)
        => to.Over((along, _) => Dimension(along)).Filter(same => same == this).Bind(_ => Over((along, axis) => to.Dimension(along).Bind(other => axis.Toward(other, progress))));

    internal float Bandwidth => Dimension(PhysicalAxis.Horizontal).Map(static axis => axis.Bandwidth).IfNone(1f);

    internal virtual bool Separable => true;

    internal Vector2 Constrained(Vector2 value) => Each(value, static (axis, held) => axis.Constrained(held));

    internal virtual Option<Vector2> Rotated(Vector2 value, float radians) => None;

    internal virtual Vector2[] Projected(Vector2[] fractions) => fractions;

    internal virtual Vector2[] Unprojected(Vector2[] square) => Valued(square);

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

    internal Vector2 Fraction(Vector2 value) => Each(value, static (axis, held) => axis.Wrapped(axis.Fraction(held)));

    internal float Fraction(PhysicalAxis along, float value) => Of(along, value, static (axis, held) => axis.Fraction(held));

    internal float Value(PhysicalAxis along, float fraction) => Of(along, fraction, static (axis, held) => axis.Value(held));

    internal Vector2 Valued(Vector2 fractions) => Each(fractions, static (axis, held) => axis.Value(held));

    internal void Fractions(PhysicalAxis along, float[] values) => Dimension(along).Iter(axis => axis.Fractions(values));

    internal void Values(PhysicalAxis along, float[] fractions) => Dimension(along).Iter(axis => axis.Values(fractions));

    internal Vector2[] Fractions(float[] x, float[] y) => Each(x, y, static (axis, held) => axis.Fractions(held));

    internal Vector2[] Fractions(ReadOnlySpan<Vector2> values)
        => Each(Lane(values, 0), Lane(values, 1), static (axis, held) => {
            axis.Fractions(held);
            axis.Wrapped(held);
        });

    internal Vector2[] Valued(ReadOnlySpan<Vector2> fractions) => Each(Lane(fractions, 0), Lane(fractions, 1), static (axis, held) => axis.Values(held));

    internal bool Contains(PhysicalAxis along, Option<AxisRange> band, float value)
        => Dimension(along).Match(Some: axis => axis.Contains(band.IfNone(axis.Domain), value), None: () => band.IfNone(AxisRange.Unit).Contains(value));

    internal (float Low, float High)[] Spans(PhysicalAxis along, float from, float to)
        => Dimension(along).Match(Some: axis => axis.Spans(from, to), None: () => [(float.Min(from, to), float.Max(from, to))]);

    internal (float Low, float High)[] Spans(PhysicalAxis along, Option<AxisRange> band)
        => band.Match(Some: held => Spans(along, held.From, held.To), None: static () => [(0f, 1f)]);

    internal static Vector2[] Densified(Vector2[] fractions, bool closed, int density)
        => [.. Enumerable.Range(0, closed ? fractions.Length : fractions.Length - 1).SelectMany(index => {
            (Vector2 from, Vector2 to) = (fractions[index], fractions[(index + 1) % fractions.Length]);
            Vector2 apart = Vector2.Abs(to - from);
            int steps = int.Max(1, int.CreateSaturating(MathF.Ceiling(float.Max(apart.X, apart.Y) * density)));
            return Enumerable.Range(0, steps).Select(step => Vector2.Lerp(from, to, step / (float)steps));
        }), .. closed ? [] : fractions.AsSpan(fractions.Length - 1)];

    private protected static float[] Lane(ReadOnlySpan<Vector2> points, int lane) => MemoryMarshal.Cast<Vector2, float>(points).AsSpan2D(points.Length, 2).GetColumn(lane).ToArray();

    private protected static Vector2[] Paired(float[] x, float[] y) {
        Vector2[] points = new Vector2[x.Length];
        Span2D<float> lanes = MemoryMarshal.Cast<Vector2, float>(points.AsSpan()).AsSpan2D(points.Length, 2);
        x.AsSpan().CopyTo(lanes.GetColumn(0));
        y.AsSpan().CopyTo(lanes.GetColumn(1));
        return points;
    }

    private protected abstract Option<PlotPlane> Over(Func<PhysicalAxis, Axis, Option<Axis>> map);

    private float Of(PhysicalAxis along, float value, Func<Axis, float, float> map) => Dimension(along).Map(axis => map(axis, value)).IfNone(value);

    private Vector2[] Each(float[] x, float[] y, Action<Axis, float[]> map) {
        Dimension(PhysicalAxis.Horizontal).Iter(axis => map(axis, x));
        Dimension(PhysicalAxis.Vertical).Iter(axis => map(axis, y));
        return Paired(x, y);
    }

    private Vector2 Each(Vector2 value, Func<Axis, float, float> map) => new(Of(PhysicalAxis.Horizontal, value.X, map), Of(PhysicalAxis.Vertical, value.Y, map));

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

        internal override Option<Vector2> Rotated(Vector2 value, float radians) => Some(value with { X = Angle.Constrained(value.X + (radians / MathF.Tau * Angle.Domain.Span)) });

        internal override Vector2[] Projected(Vector2[] fractions) {
            (float[] x, float[] y, float[] sine) = (Lane(fractions, 0), Lane(fractions, 1), new float[fractions.Length]);
            TensorPrimitives.Multiply(x, 2f, x);
            TensorPrimitives.SinCosPi(x, sine, x);
            TensorPrimitives.Multiply(y, 0.5f, y);
            TensorPrimitives.MultiplyAdd(x, y, 0.5f, x);
            TensorPrimitives.MultiplyAdd(sine, y, 0.5f, y);
            return Paired(x, y);
        }

        internal override Vector2[] Unprojected(Vector2[] square)
            => Valued(System.Array.ConvertAll(square, static at => at - new Vector2(0.5f) switch {
                var offset => new Vector2(Euclid.Modulus(MathF.Atan2(offset.Y, offset.X) / MathF.Tau, 1f), 2f * offset.Length()),
            }));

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
                path.ArcTo(Oval(center, half * ring.High), start, sweep, forceMoveTo: true);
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
        private readonly Func<Vector2[], Vector2[]> _forward;
        private readonly Func<Vector2[], Vector2[]> _inverse;
        private readonly Func<AxisRange, AxisRange, SKRect> _bounds;
        private readonly SKRect _world;

        private Mapped(Axis x, Axis y, Func<Vector2[], Vector2[]> forward, Func<Vector2[], Vector2[]> inverse, Func<AxisRange, AxisRange, SKRect> bounds, SKRect world)
            => (X, Y, _forward, _inverse, _bounds, _world) = (x, y, forward, inverse, bounds, world);

        public Axis X { get; }
        public Axis Y { get; }

        public override Option<Factor> Aspect => Factor.Validated(_world.Width / _world.Height).ToOption();

        public override Option<Axis> Dimension(PhysicalAxis along) => Some(along.Map(horizontal: X, vertical: Y));

        public static Fin<Mapped> Validated(Axis x, Axis y, Func<Vector2, Vector2> place, Func<Vector2, Vector2> unplace, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(x, y, points => System.Array.ConvertAll(points, place.Invoke), points => System.Array.ConvertAll(points, unplace.Invoke), bounds);

        public static Fin<Mapped> Validated(Axis longitude, Axis latitude, MathTransform projection, Func<AxisRange, AxisRange, SKRect> bounds)
            => Bounded(longitude, latitude, Transformed(projection), Transformed(projection.Inverse()), bounds);

        internal override bool Separable => false;

        private Vector2 Corner => new(_world.Left, _world.Top);

        private Vector2 Size => new(_world.Width, _world.Height);

        internal override Vector2[] Projected(Vector2[] fractions) => System.Array.ConvertAll(_forward(Valued(fractions)), at => (at - Corner) / Size);

        internal override Vector2[] Unprojected(Vector2[] square) => _inverse(System.Array.ConvertAll(square, at => Corner + (at * Size)));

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

        private static Fin<Mapped> Bounded(Axis x, Axis y, Func<Vector2[], Vector2[]> forward, Func<Vector2[], Vector2[]> inverse, Func<AxisRange, AxisRange, SKRect> bounds)
            => bounds(x.Domain, y.Domain) switch {
                var world => Fault.Unless(float.IsFinite(world.Width) && float.IsFinite(world.Height) && world.Width > 0f && world.Height > 0f, UIReason.Range, world)
                    .Map(_ => new Mapped(x, y, forward, inverse, bounds, world)),
            };

        private static Func<Vector2[], Vector2[]> Transformed(MathTransform transform)
            => points => {
                XY[] placed = System.Array.ConvertAll(points, static at => new XY(at.X, at.Y));
                transform.Transform(placed);
                return System.Array.ConvertAll(placed, static at => new Vector2((float)at.X, (float)at.Y));
            };
    }
}

public sealed record PlotFrame {
    private readonly Option<SKMatrix> _inverse;

    internal PlotFrame(PlotPlane plane, SKMatrix matrix) => (Plane, Matrix) = (plane, matrix);

    public PlotPlane Plane { get; init; }
    public SKMatrix Matrix { get; init { field = value; _inverse = value.Inverse; } }

    public SKPoint Point(Vector2 value) => Projected(Plane.Fraction(value));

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

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach) => Closest(detents, Point(raw), None, reach);

    internal Option<int> Closest(Seq<Vector2> values, SKPoint local, Option<PhysicalAxis> along, float reach = float.PositiveInfinity) {
        float[] apart = System.Array.ConvertAll(Placed(values), at => float.MinNumber(Apart(at, local, along), float.PositiveInfinity));
        return Some(TensorPrimitives.IndexOfMin<float>(apart)).Filter(index => index >= 0 && float.IsFinite(apart[index]) && apart[index] <= reach);
    }

    internal static float Apart(SKPoint point, SKPoint local, Option<PhysicalAxis> along)
        => along.Match(Some: axis => MathF.Abs(axis.Of((Vector2)point - (Vector2)local)), None: () => SKPoint.Distance(point, local));

    internal PlotFrame Translated(SKPoint by) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateTranslation(by.X, by.Y)) };

    internal SKPoint[] Placed(Seq<Vector2> values) => values.IsEmpty ? [] : Projected(Plane.Fractions(values.AsSpan()));

    internal SKPoint Projected(Vector2 fractions) => Matrix.MapPoint(Plane.Projected([fractions])[0]);

    internal SKPoint[] Projected(Vector2[] fractions) {
        SKPoint[] placed = MemoryMarshal.Cast<Vector2, SKPoint>(Plane.Projected(fractions)).ToArray();
        Matrix.MapPoints(placed, placed);
        return placed;
    }

    internal int Density(Pen pen) => int.Max(2, int.CreateSaturating(MathF.Ceiling(float.Max(MathF.Abs(Matrix.ScaleX), MathF.Abs(Matrix.ScaleY)) * pen.Density)));

    internal SKPoint[] Walked(Vector2[] fractions, bool closed, Pen pen) => Projected(Plane.Separable ? fractions : PlotPlane.Densified(fractions, closed, Density(pen)));

    internal Option<(float Low, float High)> Window(SKPoint local, float reach)
        => Plane.Separable
            ? _inverse.Map(held => (At: held.MapPoint(local).X, Margin: (reach + 1f) / MathF.Abs(Matrix.ScaleX))).Map(static held => (float.Clamp(held.At - held.Margin, 0f, 1f), float.Clamp(held.At + held.Margin, 0f, 1f)))
            : Some((0f, 1f));

    internal Option<Vector2> Valued(SKPoint local) => _inverse.Map(held => Plane.Value(held.MapPoint(local)));

    internal Option<Vector2[]> Valued(SKPoint[] local)
        => _inverse.Map(held => {
            Vector2[] square = new Vector2[local.Length];
            held.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
            return Plane.Unprojected(square);
        });

    internal bool Contains(SKPoint local, Option<AxisRange> across, Option<AxisRange> up)
        => Valued(local).Exists(at => Plane.Contains(PhysicalAxis.Horizontal, across, at.X) && Plane.Contains(PhysicalAxis.Vertical, up, at.Y));

    private Vector2 Scale => new(Matrix.ScaleX, Matrix.ScaleY);

    private Option<PlaneAxis> Free(PhysicalAxis along) => Plane.Dimensions.Find(held => held.Along == along) | Plane.Dimensions.Head;
}
