using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Text;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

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
        return origin.IsEmpty ? (this, local) : (Translated(SKPoint.Empty - origin), local - origin);
    }

    internal PlotFrame Translated(SKPoint by) => this with { Matrix = Matrix.PostConcat(SKMatrix.CreateTranslation(by.X, by.Y)) };

    // --- [PROJECTION]

    public SKPoint Point(Vector2 value) => Matrix.MapPoint(Plane.ProjectedUnit(value));
    public Seq<SKPoint> Points(Seq<Vector2> values) => Placed(values).ToSeqUnsafe();

    public SKPoint[] Placed(Seq<Vector2> values) {
        SKPoint[] placed = new SKPoint[values.Count];
        Span<Vector2> points = MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan());
        values.AsSpan().CopyTo(points);
        Plane.Wrapped(points);
        Mapped(points);
        return placed;
    }

    internal SKPoint Projected(Vector2 fractions) {
        Span<Vector2> point = [fractions];
        Plane.Projected(point);
        return Matrix.MapPoint(point[0]);
    }

    internal SKPoint[] Projected(Vector2[] fractions) {
        SKPoint[] placed = MemoryMarshal.Cast<Vector2, SKPoint>(fractions.AsSpan()).ToArray();
        Mapped(MemoryMarshal.Cast<SKPoint, Vector2>(placed.AsSpan()));
        return placed;
    }

    internal SKPoint[] Edge(Vector2[] fractions, bool closed, Pen pen)
        => fractions switch {
            [var from, var to] when !closed && Plane.Separable => pen.Snapped(Projected(from), Projected(to)),
            _ => Walked(fractions, closed, pen),
        };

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
            Vector2 origin = pen.Device.MapPoint(from);
            Vector2 span = (Vector2)pen.Device.MapPoint(to) - origin;
            float squared = span.LengthSquared();
            (bool flat, bool whole, bool seen) = (true, true, Figure.Placeable(from) || Figure.Placeable(to));
            foreach (SKPoint bend in bends) {
                Vector2 at = (Vector2)pen.Device.MapPoint(bend) - origin;
                float share = span == Vector2.Zero ? 0f : float.Clamp(Vector2.Dot(at, span) / squared, 0f, 1f);
                (flat, whole, seen) = (flat && Vector2.DistanceSquared(at, share * span) <= 0.25f, whole && Figure.Placeable(bend), seen || Figure.Placeable(bend));
            }

            if (!flat && seen && remaining > 0 && half != start && half != end) {
                Bend(start, half, from, middle, bends[0], remaining - 1);
                walked.Add(middle);
                Bend(half, end, middle, to, bends[2], remaining - 1);
            } else if (!flat && (!whole || remaining is 0)) walked.AddRange(bends);
        }
    }

    private void Mapped(Span<Vector2> fractions) {
        Plane.Projected(fractions);
        Span<SKPoint> points = MemoryMarshal.Cast<Vector2, SKPoint>(fractions);
        Matrix.MapPoints(points, points);
    }

    // --- [UNPROJECTION]

    public Option<Vector2> At(SKPoint local) => Valued(local).Map(Plane.Constrained);
    public Option<Vector2> Valued(SKPoint local) => _inverse.Map(inverse => Plane.Value(inverse.MapPoint(local)));
    public Option<Seq<Vector2>> Valued(SKPoint[] local) => _inverse.Map(held => Unplaced(held, local));

    internal Option<Vector2> Fractions(SKPoint local)
        => _inverse.Map(inverse => {
            SKPoint unit = inverse.MapPoint(local);
            return Plane switch {
                PlotPlane.Polar polar => polar.PolarCoordinates(unit),
                PlotPlane.Mapped => Plane.Fractions([Plane.Value(unit)])[0],
                PlotPlane.Cartesian or PlotPlane.Track => (Vector2)unit,
            };
        });

    public Option<Figure.Path> Valued(Figure.Path local)
        => _inverse.Map(held => local with {
            Vertices = Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(local.Vertices.AsSpan())),
            Holes = local.Holes.Map(hole => Unplaced(held, MemoryMarshal.Cast<Vector2, SKPoint>(hole.AsSpan()))).Strict(),
            Straight = true,
        });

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
               let lines = toSeq(points.Chunk(2)).Map(pair => new Figure.Path(toSeq(pair)) { Straight = !Plane.Separable }).Strict()
               select (Seq<Figure>)[.. lines, new Figure.Label(lines[0], text)];
    }

    internal bool Contains(SKPoint local, Option<AxisRange> across, Option<AxisRange> up) {
        return Fractions(local).Exists(at => Covered(PhysicalAxis.Horizontal, across, at.X) && Covered(PhysicalAxis.Vertical, up, at.Y));

        bool Covered(PhysicalAxis along, Option<AxisRange> band, float share)
            => band.IsNone ? AxisRange.Unit.Contains(share) : Plane.Ruler(along).Spans(band).Any(span => share >= span.Low && share <= span.High);
    }

    internal Option<Vector2> Delta(SKPoint origin, SKPoint target)
        => from start in Valued(origin)
           from end in Valued(target)
           select Plane.Dimensions.Fold(Vector2.Zero, (travel, held) => held.Along.With(travel, held.Axis.Delta(held.Along.Of(start), held.Along.Of(end))));

    private Seq<Vector2> Unplaced(SKMatrix inverse, ReadOnlySpan<SKPoint> local) {
        Vector2[] square = new Vector2[local.Length];
        inverse.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
        Plane.Unprojected(square);
        return square.ToSeqUnsafe();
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

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach) {
        SKPoint position = Point(raw);
        return Placed(detents)
            .Select((at, index) => (Index: Some(index), Distance: double.Hypot((double)at.X - position.X, (double)at.Y - position.Y)))
            .Where(detent => double.IsFinite(detent.Distance) && detent.Distance <= reach)
            .DefaultIfEmpty().MinBy(static detent => detent.Distance).Index;
    }

    private Option<(PhysicalAxis Along, Axis Axis)> Free(PhysicalAxis along) => Plane.Dimension(along).Map(axis => (Along: along, Axis: axis)) || Plane.Dimensions.Head;
}

internal sealed record Pen(float Stroke, float Spacing) {
    public static Pen Hit { get; } = new(0f, 0f);

    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    public float Icon { get; init; }
    public SKMatrix Device { get; init { field = value.Canonical; _inverse = field.Inverse; } } = SKMatrix.Identity;

    internal float Density => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint local) => _inverse.Map(inverse => inverse.MapPoint(Vector2.Round(Device.MapPoint(local), MidpointRounding.ToEven))).IfNone(local);

    internal SKPoint[] Snapped(SKPoint from, SKPoint to)
        => _inverse.Map<SKPoint[]>(inverse => {
            Vector2 start = Device.MapPoint(from);
            Vector2 end = Device.MapPoint(to);
            Vector2 shift = new(MathF.Round(Device.MapRadius(Stroke), MidpointRounding.ToEven) / 2f);
            SKPoint Snap(Vector2 device, Vector2 lanes) => inverse.MapPoint(Vector2.Lerp(device, Vector2.Round(device - shift, MidpointRounding.ToEven) + shift, lanes));
            return (start.X == end.X, start.Y == end.Y) switch {
                (true, _) => [Snap(start, Vector2.UnitX), Snap(end, Vector2.UnitX)],
                (_, true) => [Snap(start, Vector2.UnitY), Snap(end, Vector2.UnitY)],
                _ => [from, to],
            };
        }).IfNone(() => [from, to]);
}
