using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlotFrame {
    private readonly Option<SKMatrix> _inverse;

    internal PlotFrame(PlotPlane plane, SKMatrix matrix) => (Plane, Matrix) = (plane, matrix);

    public PlotPlane Plane { get; init; }
    public SKMatrix Matrix { get; init { field = value.Canonical; _inverse = field.Inverse; } }

    public PlotFrame Magnified(SKPoint center, Factor scale) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateScale((float)scale, (float)scale, center.X, center.Y)) };

    public Fin<Seq<Figure>> Dimensioned(Vector2 start, Vector2 end, float offset, Vector2 tick, float extension, Seq<Span> text) {
        Vector2 origin = Point(start);
        Vector2 target = Point(end);
        float length = Vector2.Distance(origin, target);
        return from valid in Fault.Unless(length is > 0f and < float.PositiveInfinity && Figure.Placeable(tick)
                   && float.IsFinite(offset) && extension is >= 0f and < float.PositiveInfinity, SkiaReason.Range, (start, end, offset, tick, extension))
               let tangent = (target - origin) / length
               let normal = new Vector2(-tangent.Y, tangent.X)
               let shift = offset * normal
               let stroke = tick.X * tangent + tick.Y * normal
               let left = origin + shift
               let right = target + shift
               let overhang = tangent * extension
               let segments = Seq<(Vector2 From, Vector2 To)>((left - overhang, right + overhang),
                   (origin, left), (target, right), (left - stroke, left + stroke), (right - stroke, right + stroke))
               from points in Valued([.. segments.Bind(static segment => Seq((SKPoint)segment.From, (SKPoint)segment.To))])
                   .Filter(static values => values.ForAll(Figure.Placeable)).ToFin(Fault.Of(SkiaReason.Unfit, (start, end)))
               let lines = toSeq(points.Chunk(2)).Map(static pair => new Figure.Path(toSeq(pair))).Strict()
               select (Seq<Figure>)[.. lines, new Figure.Label(lines[0], text)];
    }

    public SKPoint Point(Vector2 value) => Map(value, wrap: true);

    public Seq<SKPoint> Points(Seq<Vector2> values) => toSeq(Placed(values));

    public Option<Vector2> At(SKPoint local) => Valued(local).Map(Plane.Constrained);

    public float Pixels(PhysicalAxis along) => Pixels(along, SKMatrix.Identity);

    internal float Pixels(PhysicalAxis along, SKMatrix device)
        => device.MapVector(Matrix.MapVector(along.With(Vector2.Zero, 1f))).Length * Plane.Length(along);

    public SKPoint Clamped(SKPoint local) {
        SKRect box = Box.Standardized;
        return new SKPoint(float.Clamp(local.X, box.Left, box.Right), float.Clamp(local.Y, box.Top, box.Bottom));
    }

    public SKRect Clamped(SKRect rect) {
        SKRect box = Box.Standardized;
        SKRect item = rect.Standardized;
        Vector2 size = Vector2.Min(new Vector2(item.Width, item.Height), new Vector2(box.Width, box.Height));
        Vector2 low = box.Location;
        Vector2 high = Vector2.Max(low, new Vector2(box.Right, box.Bottom) - size);
        return SKRect.Create(Vector2.Clamp(item.Location, low, high), new SKSize(size.X, size.Y));
    }

    public bool IsIsotropicLinear
        => (Plane, Matrix) switch {
            (PlotPlane.Cartesian { X: Axis.Linear x, Y: Axis.Linear y }, { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f })
                when x.Exponent == Factor.Unit && y.Exponent == Factor.Unit => Isotropic(float.Abs(Matrix.ScaleX / x.Domain.Span), float.Abs(Matrix.ScaleY / y.Domain.Span)),
            (PlotPlane.Cartesian or PlotPlane.Mapped or PlotPlane.Polar or PlotPlane.Track, _) => false,
        };

    private static bool Isotropic(float across, float up) {
        float upper = float.Max(across, up);
        return upper is > 0f and < float.PositiveInfinity && float.Abs(across - up) <= 1e-4f * upper;
    }

    internal SKRect Box => Matrix.MapRect(SKRect.Create(1f, 1f));

    internal bool Resolves => Plane.Dimensions.ForAll(held => held.Axis.Resolves(Pixels(held.Along)));

    internal int Sign(PhysicalAxis along) => MathF.Sign(along.Of(Scale));

    internal int Sign(Bearing toward) => toward.Sign * Sign(toward.Along);

    internal Option<Vector2> Delta(SKPoint origin, SKPoint target)
        => from start in Valued(origin)
           from end in Valued(target)
           select Plane.Dimensions.Fold(Vector2.Zero, (travel, held) => held.Along.With(travel, held.Axis.Delta(held.Along.Of(start), held.Along.Of(end))));

    internal Vector2 Stepped(Vector2 held, PhysicalAxis along, int steps, float least)
        => Free(along).Map(free => free.Along.With(held, free.Axis.Snapped(free.Along.Of(held), steps, least / Pixels(free.Along)))).IfNone(held);

    internal Vector2 Ended(Vector2 held, PhysicalAxis along, int sign) => Free(along).Map(free => free.Along.With(held, sign > 0 ? free.Axis.Domain.To : free.Axis.Domain.From)).IfNone(held);

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach) {
        SKPoint position = Point(raw);
        return toSeq(Points(detents)
            .Map((at, index) => (Index: index, Distance: double.Hypot((double)at.X - position.X, (double)at.Y - position.Y)))
            .Filter(detent => double.IsFinite(detent.Distance) && detent.Distance <= reach)
            .MinItemsBy(static detent => detent.Distance)).Head.Map(static detent => detent.Index);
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

    internal SKPoint Projected(Vector2 fractions) => Map(fractions, wrap: false);

    private SKPoint Map(Vector2 value, bool wrap) {
        Span<Vector2> point = [value];
        if (wrap) Plane.Wrapped(point);
        Mapped(point, Matrix);
        return point[0];
    }

    internal SKPoint[] Projected(Vector2[] fractions) {
        SKPoint[] placed = MemoryMarshal.Cast<Vector2, SKPoint>(fractions.AsSpan()).ToArray();
        Mapped(MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan()), Matrix);
        return placed;
    }

    private void Mapped(Span<Vector2> fractions, SKMatrix matrix) {
        Plane.Projected(fractions);
        Span<SKPoint> points = MemoryMarshal.Cast<Vector2, SKPoint>(fractions);
        matrix.MapPoints(points, points);
    }

    internal SKPoint[] Walked(Vector2[] fractions, bool closed, Pen pen) {
        int density = int.Max(2, int.CreateSaturating(MathF.Ceiling(MathF.Abs(float.MaxMagnitude(Matrix.ScaleX, Matrix.ScaleY)) * pen.Density)));
        return Projected(Plane.Separable || fractions.Length is 0 ? fractions : [
            .. from pair in fractions.Zip(closed ? fractions.Skip(1).Append(fractions[0]) : fractions.Skip(1))
               let steps = int.Max(1, int.CreateSaturating(MathF.Ceiling(MathF.Abs(float.MaxMagnitude(pair.Second.X - pair.First.X, pair.Second.Y - pair.First.Y)) * density)))
               from step in Enumerable.Range(0, steps)
               select Vector2.Lerp(pair.First, pair.Second, step / (float)steps),
            .. closed ? [] : fractions[^1..],
        ]);
    }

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

    internal Option<Vector2> Valued(SKPoint local) => _inverse.Map(inverse => Plane.Value(inverse.MapPoint(local)));

    internal Option<Seq<Vector2>> Valued(SKPoint[] local) => _inverse.Map(held => Unplaced(held, local));

    internal Option<Figure.Path> Valued(Figure.Path local)
        => _inverse.Map(held => local with {
            Vertices = Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(local.Vertices.AsSpan())),
            Holes = local.Holes.Map(hole => Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(hole.AsSpan()))).Strict(),
            Space = PathSpace.Screen,
        });

    internal bool Contains(SKPoint local, Option<AxisRange> across, Option<AxisRange> up)
        => Valued(local).Exists(at => Plane.Contains(PhysicalAxis.Horizontal, across, at.X) && Plane.Contains(PhysicalAxis.Vertical, up, at.Y));

    private Vector2 Scale => new(Matrix.ScaleX, Matrix.ScaleY);

    private Option<(PhysicalAxis Along, Axis Axis)> Free(PhysicalAxis along) => Plane.Dimensions.Find(held => held.Along == along) | Plane.Dimensions.Head;

    private Seq<Vector2> Unplaced(SKMatrix inverse, ReadOnlySpan<SKPoint> local) {
        Vector2[] square = new Vector2[local.Length];
        inverse.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
        Plane.Unprojected(square);
        return toSeq(square);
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

internal static class SkiaMatrices {
    extension(SKMatrix matrix) {
        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;

        internal SKMatrix Canonical
            => new(
                Samples.Canonical(matrix.ScaleX), Samples.Canonical(matrix.SkewX), Samples.Canonical(matrix.TransX),
                Samples.Canonical(matrix.SkewY), Samples.Canonical(matrix.ScaleY), Samples.Canonical(matrix.TransY),
                Samples.Canonical(matrix.Persp0), Samples.Canonical(matrix.Persp1), Samples.Canonical(matrix.Persp2));
    }
}
