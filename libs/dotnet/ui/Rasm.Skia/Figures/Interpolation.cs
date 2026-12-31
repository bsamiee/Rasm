using System.Numerics;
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
        => Outline.Built(path => Edges(path, [.. knots.Map(static knot => (SKPoint)knot)], Chords, closed));

    internal void Edges(SKPathBuilder path, SKPoint[] knots, Func<SKPoint[], double[]> at, bool closed, bool reversed = false) {
        if (knots.Length is 0) return;
        if (!System.Array.TrueForAll(knots, static point => Figure.Placeable(point))) {
            if (!closed && !reversed) Samples.Runs(System.Array.ConvertAll(knots, static point => Figure.Placeable(point)), 0, knots.Length)
                .Iter(run => Edges(path, knots[run.Start..run.End], Chords, closed: false));
            return;
        }

        (Spline.Filter(_ => knots.Length >= 3).Bind(spline => Fitted(knots, at, spline, closed))
            || Bump.Filter(_ => knots.Length >= 2).Map(along => Bumped(knots, along, closed))).Match(
            Some: controls => {
                if (reversed) path.LineTo(knots[^1]);
                else path.MoveTo(knots[0]);
                for (int index = 0; index < controls.Length; index++) {
                    int segment = reversed ? controls.Length - 1 - index : index;
                    (Vector2 first, Vector2 second) = controls[segment];
                    if (reversed) path.CubicTo(second, first, knots[segment]);
                    else path.CubicTo(first, second, knots[(segment + 1) % knots.Length]);
                }

                if (closed) path.Close();
            },
            None: () => {
                if (reversed) for (int index = knots.Length - 1; index >= 0; index--) path.LineTo(knots[index]);
                else path.AddPoly(knots, closed);
            });
    }

    internal static double[] Chords(SKPoint[] knots)
        => [.. SuperEnumerable.Scan(knots.Zip(knots.Skip(1), static (from, to) => double.Hypot((double)to.X - from.X, (double)to.Y - from.Y)),
            0d, static (length, step) => length + step)];

    private static Option<(Vector2 First, Vector2 Second)[]> Fitted(SKPoint[] knots, Func<SKPoint[], double[]> at, Func<double[], double[], CubicSpline> spline, bool closed) {
        int overlap = closed ? 2 : 0;
        SKPoint[] wound = closed ? [.. knots[^overlap..], .. knots, .. knots[..overlap]] : knots;
        return Some(at(wound)).Filter(static along => Enumerable.Range(1, along.Length - 1).All(index => along[index - 1] < along[index]))
            .Map<(Vector2 First, Vector2 Second)[]>(along => {
                CubicSpline across = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.X));
                CubicSpline up = spline(along, System.Array.ConvertAll(wound, static knot => (double)knot.Y));
                Vector2[] tangents = [.. along.Skip(overlap).Take(knots.Length).Select(held => new Vector2((float)across.Differentiate(held), (float)up.Differentiate(held)))];
                return [.. Enumerable.Range(0, knots.Length - (closed ? 0 : 1)).Select(index => {
                    int next = (index + 1) % knots.Length;
                    float third = (float)((along[overlap + index + 1] - along[overlap + index]) / 3d);
                    return ((Vector2)knots[index] + tangents[index] * third, (Vector2)knots[next] - tangents[next] * third);
                })];
            });
    }

    private static (Vector2 First, Vector2 Second)[] Bumped(SKPoint[] knots, PhysicalAxis along, bool closed)
        => [.. Enumerable.Range(0, knots.Length - (closed ? 0 : 1)).Select(index => {
            (Vector2 from, Vector2 to) = ((Vector2)knots[index], (Vector2)knots[(index + 1) % knots.Length]);
            float middle = float.Lerp(along.Of(from), along.Of(to), 0.5f);
            return (along.With(from, middle), along.With(to, middle));
        })];
}
