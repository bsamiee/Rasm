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

    public SKPoint Point(Vector2 value) => Placed([value])[0];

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

    internal Option<int> Nearest(Vector2 raw, Seq<Vector2> detents, float reach)
        => Closest(detents.AsSpan(), Point(raw), None).Filter(held => held.Apart <= reach).Map(static held => held.Index);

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

    internal SKPoint Projected(Vector2 fractions) => Projected([fractions])[0];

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

    internal SKPoint[] Walked(Vector2[] fractions, bool closed, Pen pen) {
        int density = Density(pen);
        return Projected(Plane.Separable || fractions.Length is 0 ? fractions : [
            .. from pair in fractions.Zip(closed ? [.. fractions[1..], fractions[0]] : fractions[1..])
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

    internal Option<Vector2> Valued(SKPoint local) => Valued([local]).Map(static values => values[0]);

    internal Option<Seq<Vector2>> Valued(SKPoint[] local)
        => _inverse.Map(held => {
            Vector2[] square = new Vector2[local.Length];
            held.MapPoints(MemoryMarshal.Cast<Vector2, SKPoint>(square.AsSpan()), local);
            Plane.Unprojected(square);
            return toSeq(square);
        });

    internal Option<Figure.Path> Valued(Figure.Path local) => Valued([.. local.Vertices.Map(static at => (SKPoint)at)]).Map(values => local with { Vertices = values });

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

    internal SKPoint Snapped(SKPoint local) => Snapped(local, 0f, Vector2.One);

    internal (SKPoint From, SKPoint To) Snapped(SKPoint from, SKPoint to)
        => (Start: Device.MapPoint(from), End: Device.MapPoint(to), Half: MathF.Round(Device.MapRadius(Stroke), MidpointRounding.ToEven) / 2f) switch {
            var held when held.Start.X.CompareTo(held.End.X) is 0 => (Snapped(from, held.Half, Vector2.UnitX), Snapped(to, held.Half, Vector2.UnitX)),
            var held when held.Start.Y.CompareTo(held.End.Y) is 0 => (Snapped(from, held.Half, Vector2.UnitY), Snapped(to, held.Half, Vector2.UnitY)),
            _ => (from, to),
        };

    private SKPoint Snapped(SKPoint local, float offset, Vector2 lanes)
        => (from inverse in _inverse
            let device = (Vector2)Device.MapPoint(local)
            let shift = new Vector2(offset)
            select inverse.MapPoint(Vector2.Lerp(device, Vector2.Round(device - shift, MidpointRounding.ToEven) + shift, lanes))).IfNone(local);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaMatrices {
    extension(SKMatrix matrix) {
        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;
    }
}
