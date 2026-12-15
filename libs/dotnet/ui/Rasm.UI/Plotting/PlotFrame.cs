using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.UI.Layout;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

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

internal sealed record Pen(float Stroke, float Spacing) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    public static Pen Hit { get; } = new(0f, 0f);

    public float Icon { get; init; }
    public SKMatrix Device { get; init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal float Density => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint local) {
        SKPoint device = Device.MapPoint(local);
        return Local(new SKPoint(Grid(device.X, 0f), Grid(device.Y, 0f)), local);
    }

    internal (SKPoint From, SKPoint To) Snapped(SKPoint from, SKPoint to)
        => (Start: Device.MapPoint(from), End: Device.MapPoint(to), Half: MathF.Round(Device.MapRadius(Stroke), MidpointRounding.ToEven) / 2f) switch {
            var held when held.Start.X.CompareTo(held.End.X) is 0 =>
                (Local(held.Start with { X = Grid(held.Start.X, held.Half) }, from), Local(held.End with { X = Grid(held.End.X, held.Half) }, to)),
            var held when held.Start.Y.CompareTo(held.End.Y) is 0 =>
                (Local(held.Start with { Y = Grid(held.Start.Y, held.Half) }, from), Local(held.End with { Y = Grid(held.End.Y, held.Half) }, to)),
            _ => (from, to),
        };

    private static float Grid(float device, float offset) => MathF.Round(device - offset, MidpointRounding.ToEven) + offset;

    private SKPoint Local(SKPoint device, SKPoint local) => _inverse.Map(held => held.MapPoint(device)).IfNone(local);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaMatrices {
    extension(SKMatrix matrix) {
        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;
    }
}
