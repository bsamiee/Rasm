using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics.Interpolation;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Interpolation {
    public static readonly Interpolation Linear = new();
    public static readonly Interpolation Bezier = new();
    public static readonly Interpolation Monotone = new() { Spline = Some(CubicSpline.InterpolatePchipSorted) };

    public static readonly Interpolation Makima = new() {
        Spline = Some<Func<double[], double[], CubicSpline>>(static (x, y) => x.Length >= 5 ? CubicSpline.InterpolateMakimaSorted(x, y) : CubicSpline.InterpolatePchipSorted(x, y)),
    };

    public static readonly Interpolation Natural = new() { Spline = Some(CubicSpline.InterpolateNaturalSorted) };
    public static readonly Interpolation BumpX = new() { Bump = Some(PhysicalAxis.Horizontal) };
    public static readonly Interpolation BumpY = new() { Bump = Some(PhysicalAxis.Vertical) };

    [IgnoreMember]
    private Option<Func<double[], double[], CubicSpline>> Spline { get; init; }

    [IgnoreMember]
    private Option<PhysicalAxis> Bump { get; init; }

    public SKPath Through(Seq<Vector2> knots, bool closed = false)
        => Outline.Built(path => Edges(path, MemoryMarshal.Cast<Vector2, SKPoint>(knots.AsSpan()).ToArray(), closed));

    internal void Edges(SKPathBuilder path, SKPoint[] knots, bool closed, bool reversed = false, Option<Vector2[]> samples = default) {
        if (knots.Length is 0) return;
        if (!TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<SKPoint, float>(knots.AsSpan()))) {
            if (!closed && !reversed) Samples.Runs(System.Array.ConvertAll(knots, static point => Figure.Placeable(point)), 0, knots.Length)
                .Iter(run => Edges(path, knots[run.Start..run.End], closed: false));
            return;
        }

        int stride = this == Bezier ? 3 : 1;
        int count = knots.Length - (closed && this != Bezier ? 0 : 1);
        Option<Func<int, int, (SKPoint First, SKPoint Second)>> curve = this == Bezier && count % stride is 0
            ? Some<Func<int, int, (SKPoint First, SKPoint Second)>>((from, _) => (knots[from + 1], knots[from + 2]))
            : Spline.Filter(_ => knots.Length >= 3).Bind(spline => Fitted(knots, samples, spline, closed))
                || Bump.Filter(_ => knots.Length >= 2).Map<Func<int, int, (SKPoint First, SKPoint Second)>>(along => (from, to) => {
                    float middle = float.Lerp(along.Of(knots[from]), along.Of(knots[to]), 0.5f);
                    return (along.With(knots[from], middle), along.With(knots[to], middle));
                });
        curve.Match(
            Some: controls => {
                if (reversed) path.LineTo(knots[^1]);
                else path.MoveTo(knots[0]);
                for (int offset = 0; offset < count; offset += stride) {
                    int from = reversed ? count - offset - stride : offset;
                    int to = (from + stride) % knots.Length;
                    (SKPoint first, SKPoint second) = controls(from, to);
                    if (reversed) path.CubicTo(second, first, knots[from]);
                    else path.CubicTo(first, second, knots[to]);
                }

                if (closed) path.Close();
            },
            None: () => {
                if (reversed) for (int index = knots.Length - 1; index >= 0; index--) path.LineTo(knots[index]);
                else path.AddPoly(knots, closed);
            });
    }

    private static Option<Func<int, int, (SKPoint First, SKPoint Second)>> Fitted(SKPoint[] knots, Option<Vector2[]> samples, Func<double[], double[], CubicSpline> spline, bool closed) {
        int overlap = closed ? 2 : 0;
        SKPoint[] wound = closed ? [.. knots[^overlap..], .. knots, .. knots[..overlap]] : knots;
        double[] positions = samples.Match(
            Some: static line => System.Array.ConvertAll(line, at => Math.Abs((double)at.X - line[0].X)),
            None: () => [.. SuperEnumerable.Scan(wound.Zip(wound.Skip(1), static (from, to) => double.Hypot((double)to.X - from.X, (double)to.Y - from.Y)), 0d, static (sum, step) => sum + step)]);
        return Some(positions).Filter(static along => Enumerable.Range(1, along.Length - 1).All(index => along[index - 1] < along[index]))
            .Map<Func<int, int, (SKPoint First, SKPoint Second)>>(along => {
                CubicSpline across = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.X));
                CubicSpline up = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.Y));
                Vector2[] tangents = [.. along.Skip(overlap).Take(knots.Length).Select(held => new Vector2((float)across.Differentiate(held), (float)up.Differentiate(held)))];
                return (index, next) => {
                    float third = (float)((along[overlap + index + 1] - along[overlap + index]) / 3d);
                    return ((Vector2)knots[index] + tangents[index] * third, (Vector2)knots[next] - tangents[next] * third);
                };
            });
    }
}
