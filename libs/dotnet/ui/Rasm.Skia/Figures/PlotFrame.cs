using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Text;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlotFrame {
    private readonly Option<SKMatrix> _inverse;

    public PlotPlane Plane { get; init; }
    public SKMatrix Matrix { get; init { field = value.Canonical; _inverse = field.Inverse; } }

    internal PlotFrame(PlotPlane plane, SKMatrix matrix) => (Plane, Matrix) = (plane, matrix);

    public bool Rectilinear => Plane.Separable && Matrix is { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f };

    public bool IsIsotropicLinear
        => Rectilinear && Plane is PlotPlane.Cartesian { X: Axis.Continuous { Scale.Curve: ScaleCurve.Linear } x, Y: Axis.Continuous { Scale.Curve: ScaleCurve.Linear } y }
            && (float.Abs(Matrix.ScaleX / x.Domain.Span), float.Abs(Matrix.ScaleY / y.Domain.Span)) is (var across, var up)
            && float.Max(across, up) is > 0f and < float.PositiveInfinity and var upper && float.Abs(across - up) <= 1e-4f * upper;

    public SKRect Box => Matrix.MapRect(SKRect.Create(1f, 1f));

    internal bool Resolves => Plane.Dimensions.ForAll(held => held.Axis.Resolves(Pixels(held.Along)));

    public float Pixels(PhysicalAxis along) => Pixels(along, SKMatrix.Identity);

    internal float Pixels(PhysicalAxis along, SKMatrix device)
        => device.MapVector(Matrix.MapVector(along.With(Vector2.Zero, 1f))).Length * Plane.Length(along);

    // --- [TRANSFORMS]

    public PlotFrame Magnified(SKPoint center, Factor scale) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateScale((float)scale, (float)scale, center.X, center.Y)) };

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
        if (Plane.Separable || fractions.Length < 2) return Projected(fractions);
        float pixels = float.Max(Pixels(PhysicalAxis.Horizontal, pen.Device), Pixels(PhysicalAxis.Vertical, pen.Device));
        int depth = int.Clamp(int.CreateSaturating(MathF.Ceiling(MathF.Log2(pixels))), 2, -float.ILogB(float.BitIncrement(1f) - 1f));
        SKPoint[] knots = Projected(fractions);
        List<SKPoint> walked = [with(knots.Length), knots[0]];
        for (int from = 0; from < fractions.Length - (closed ? 0 : 1); from++) {
            int to = (from + 1) % fractions.Length;
            Subdivide(fractions[from], fractions[to], knots[from], knots[to], Projected(Vector2.Lerp(fractions[from], fractions[to], 0.5f)), depth);
        }

        if (closed) walked.RemoveAt(walked.Count - 1);
        return [.. walked];

        void Subdivide(Vector2 start, Vector2 end, SKPoint from, SKPoint to, SKPoint middle, int remaining) {
            Vector2 half = Vector2.Lerp(start, end, 0.5f);
            Span<Vector2> quarters = [Vector2.Lerp(start, half, 0.5f), Vector2.Lerp(half, end, 0.5f)];
            Mapped(quarters);
            (SKPoint first, SKPoint last) = (quarters[0], quarters[1]);
            (Vector2 a, Vector2 b) = (pen.Device.MapPoint(from), pen.Device.MapPoint(to));
            bool flat = Close(first) && Close(middle) && Close(last);
            if (!flat && remaining > 0 && half != start && half != end
                && (Figure.Placeable(from) || Figure.Placeable(to) || Figure.Placeable(first) || Figure.Placeable(middle) || Figure.Placeable(last))) {
                Subdivide(start, half, from, middle, first, remaining - 1);
                Subdivide(half, end, middle, to, last, remaining - 1);
            } else {
                if (!flat && (!Figure.Placeable(first) || !Figure.Placeable(middle) || !Figure.Placeable(last) || remaining is 0)) walked.AddRange([first, middle, last]);
                walked.Add(to);
            }

            bool Close(SKPoint sample) {
                Vector2 at = pen.Device.MapPoint(sample);
                (double x, double y) = ((double)b.X - a.X, (double)b.Y - a.Y);
                (double dx, double dy) = ((double)at.X - a.X, (double)at.Y - a.Y);
                double length = x * x + y * y;
                double along = length > 0d ? double.Clamp((dx * x + dy * y) / length, 0d, 1d) : 0d;
                (double crossX, double crossY) = (dx - along * x, dy - along * y);
                return crossX * crossX + crossY * crossY <= 0.25d;
            }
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

    // --- [BOUNDS]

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
            .MinItemsBy(static detent => detent.Distance)).Head.Map(static detent => detent.Index);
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
