using System.Collections.Generic;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct LuminanceRange {
    private const double Flare = 0.05d;

    public static LuminanceRange Full { get; } = new(0d, 1d);

    public double Darkest { get; }
    public double Lightest { get; }

    private LuminanceRange(double darkest, double lightest) => (Darkest, Lightest) = (darkest, lightest);

    public static Option<LuminanceRange> Of(double darkest, double lightest)
        => double.IsFinite(darkest) && double.IsFinite(lightest) && darkest <= lightest
            ? Some(new LuminanceRange(double.Clamp(darkest, 0d, 1d), double.Clamp(lightest, 0d, 1d))) : None;

    public static Option<LuminanceRange> Covering(Seq<double> luminances) => Covering(luminances.Choose(static luminance => Of(luminance, luminance)));

    public static Option<LuminanceRange> Covering(Seq<LuminanceRange> ranges)
        => ranges.Head.Map(first => ranges.Tail.Fold(first, static (held, next)
            => new LuminanceRange(double.Min(held.Darkest, next.Darkest), double.Max(held.Lightest, next.Lightest))));

    internal static LuminanceRange At(double luminance) => new(luminance, luminance);

    internal LuminanceRange Toward(double luminance, double share) => new(double.Lerp(Darkest, luminance, share), double.Lerp(Lightest, luminance, share));

    public double Contrast(double luminance, double alpha = 1d) {
        double nearest = double.Clamp(luminance, Darkest, Lightest);
        double composite = double.Lerp(nearest, luminance, alpha);
        return (double.Max(nearest, composite) + Flare) / (double.Min(nearest, composite) + Flare);
    }
}

public closed record ToneField {
    public sealed record Uniform(LuminanceRange Range) : ToneField;

    public sealed record Grid(
        SKRect Bounds,
        int Columns,
        int Rows,
        ReadOnlyMemory<Option<LuminanceRange>> Cells,
        Option<LuminanceRange> Outside = default) : ToneField {
        public Seq<(T Id, UnitPoint At)> Crossings<T>(Seq<(T Id, float Level, UnitPoint Near)> targets, UnitRect area,
            Func<LuminanceRange, double> sample) where T : notnull {
            return targets.IsEmpty || Columns <= 0 || Rows <= 0 || (long)Columns * Rows != Cells.Length ? [] : Find();

            Seq<(T Id, UnitPoint At)> Find() {
                Vector2 low = Vector2.Min(area.Low.Vector, area.High.Vector);
                Vector2 high = Vector2.Max(area.Low.Vector, area.High.Vector);
                int firstColumn = int.Clamp(int.CreateSaturating(float.Floor(low.X * Columns - 0.5f)), 0, Columns - 1);
                int lastColumn = int.Clamp(int.CreateSaturating(float.Ceiling(high.X * Columns - 0.5f)), firstColumn, Columns - 1);
                int firstRow = int.Clamp(int.CreateSaturating(float.Floor(low.Y * Rows - 0.5f)), 0, Rows - 1);
                int lastRow = int.Clamp(int.CreateSaturating(float.Ceiling(high.Y * Rows - 0.5f)), firstRow, Rows - 1);
                int width = lastColumn - firstColumn + 1;
                int height = lastRow - firstRow + 1;
                float[] tones = [.. from row in Enumerable.Range(firstRow, height)
                                    from column in Enumerable.Range(firstColumn, width)
                                    select (float)Cells.Span[row * Columns + column].Map(sample).Filter(double.IsFinite).IfNone(double.NaN)];
                return targets.Choose(target => {
                    Vector2 preferred = target.Near.Vector;
                    (Vector2 point, float distance) = Edges(1, height, width - 1, target.Level)
                        .Concat(Edges(width, height - 1, width, target.Level))
                        .Select(at => (At: at, Distance: Vector2.DistanceSquared(at, preferred)))
                        .DefaultIfEmpty((At: default, Distance: float.PositiveInfinity)).MinBy(static hit => hit.Distance);
                    return float.IsFinite(distance) ? Some((target.Id, UnitPoint.Clamped(point))) : None;
                }).Strict();

                IEnumerable<Vector2> Edges(int stride, int rowCount, int columnCount, float level)
                    => from row in Enumerable.Range(0, rowCount)
                       from column in Enumerable.Range(0, columnCount)
                       let at = row * width + column
                       let first = tones[at]
                       let second = tones[at + stride]
                       where first != second && float.Min(first, second) <= level && level <= float.Max(first, second)
                       let place = Vector2.Lerp(Center(at), Center(at + stride), (float)(((double)level - first) / ((double)second - first)))
                       where place.X >= low.X && place.X <= high.X && place.Y >= low.Y && place.Y <= high.Y
                       select place;

                Vector2 Center(int at) => new((firstColumn + at % width + 0.5f) / Columns, (firstRow + at / width + 0.5f) / Rows);
            }
        }

        internal Option<LuminanceRange> Sampled(SKRect frame) {
            SKRect overlap = SKRect.Intersect(Bounds, frame);
            return overlap is { Width: > 0f, Height: > 0f } ? Range() : Outside;

            Option<LuminanceRange> Range() {
                int left = int.Clamp(int.CreateSaturating(double.Floor(((double)overlap.Left - Bounds.Left) * Columns / Bounds.Width)), 0, Columns);
                int right = int.Clamp(int.CreateSaturating(double.Ceiling(((double)overlap.Right - Bounds.Left) * Columns / Bounds.Width)), left, Columns);
                int top = int.Clamp(int.CreateSaturating(double.Floor(((double)overlap.Top - Bounds.Top) * Rows / Bounds.Height)), 0, Rows);
                int bottom = int.Clamp(int.CreateSaturating(double.Ceiling(((double)overlap.Bottom - Bounds.Top) * Rows / Bounds.Height)), top, Rows);
                return LuminanceRange.Covering((Bounds.Contains(frame) ? [] : Outside.ToSeq())
                    + toSeq(from row in Enumerable.Range(top, bottom - top)
                            from column in Enumerable.Range(left, right - left)
                            select Cells.Span[row * Columns + column]).Somes());
            }
        }
    }

    public Option<LuminanceRange> Over(SKRect frame)
        => frame is { Width: > 0f, Height: > 0f } && Figure.Placeable(frame) ? this switch {
            Uniform { Range: var range } => Some(range),
            Grid { Rows: > 0, Columns: > 0, Bounds: { Width: > 0f, Height: > 0f } } grid
                when Figure.Placeable(grid.Bounds) && (long)grid.Rows * grid.Columns == grid.Cells.Length => grid.Sampled(frame),
            Grid => Option<LuminanceRange>.None,
        } : None;
}
