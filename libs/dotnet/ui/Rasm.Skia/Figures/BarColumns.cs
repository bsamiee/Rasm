using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class BarColumns(Figure.Bars bars, PlotFrame frame) {
    private readonly (int First, int Count, int Stride) _drawn = Drawn(bars, frame);

    internal bool Single => _drawn.Stride is 1;

    private static (int First, int Count, int Stride) Drawn(Figure.Bars bars, PlotFrame frame) {
        (int start, int end) = bars.Values.Visible(frame.Plane, bars.Domain);
        int stride = (bars.Floor, frame.Pixels(PhysicalAxis.Horizontal) / (float)bars.MinimumPixels) switch {
            (Floor.Baseline, > 0f and < float.PositiveInfinity and var columns) when frame.Plane.Separable
                => int.Clamp(int.CreateSaturating(float.Ceiling((end - start) / columns)), 1, int.Max(1, end - start)),
            (Floor.Baseline or Floor.Lower, _) => 1,
        };
        int first = start / stride;
        return (first, start == end ? 0 : (end - 1) / stride - first + 1, stride);
    }

    private Seq<(SKRect Rect, DataPoint Datum)> From(int index) {
        int count = int.Min(_drawn.Stride, bars.Values.Items.Length - index);
        float half = (float)(count * (double)(float)bars.Width * frame.Plane.Bandwidth * double.Abs(bars.Values.Spacing(bars.Domain)) / 2d);
        float center = float.Lerp(bars.Values.Across(bars.Domain, index), bars.Values.Across(bars.Domain, index + count - 1), 0.5f);
        return from floor in bars.Floor.At(index).Filter(float.IsFinite).ToSeq()
               from side in Seq(-1, 1)
               from peak in bars.Values.PeakAt(index, index + count, minimum: side < 0).ToSeq()
               let bar = new SKRect(center - half, floor, center + half, peak.Value)
               where bar.Width is > 0f and < float.PositiveInfinity && float.IsFinite(bar.Height) && MathF.Sign(bar.Height) == side
               select (bar, new DataPoint(peak.Index, new Vector2(bars.Values.Across(bars.Domain, peak.Index), peak.Value)));
    }

    // --- [DRAWING]

    internal void Enclose(SKPathBuilder path, Pen pen) {
        PlotPlane plane = frame.Plane;
        (Axis across, Axis up) = (plane.Ruler(PhysicalAxis.Horizontal), plane.Ruler(PhysicalAxis.Vertical));
        Vector2[] corners = plane.Fractions([.. toSeq(Enumerable.Range(_drawn.First, _drawn.Count)).Bind(column => From(column * _drawn.Stride))
            .Bind(static bar => Seq((Vector2)bar.Rect.Location, new Vector2(bar.Rect.Right, bar.Rect.Bottom)))]);
        toSeq(Enumerable.Range(0, corners.Length / 2)).Iter(index => {
            (Vector2 low, Vector2 high) = (corners[2 * index], corners[2 * index + 1]);
            plane.Enclose(path, frame, pen, across.Covered(low.X, high.X), up.Covered(low.Y, high.Y));
        });
    }

    // --- [HITS]

    internal Seq<(SKRect Rect, DataPoint Datum)> At(SKPoint local)
        => frame.Valued(local).Filter(Figure.Placeable).Map(at => (at.Y, Column: bars.Values.IndexAt(bars.Domain, at.X) / _drawn.Stride))
            .Filter(held => held.Column >= _drawn.First && held.Column - _drawn.First < _drawn.Count)
            .Map(held => toSeq(From(held.Column * _drawn.Stride).OrderBy(bar =>
                float.Abs(held.Y - float.Clamp(held.Y, float.Min(bar.Rect.Top, bar.Rect.Bottom), float.Max(bar.Rect.Top, bar.Rect.Bottom)))))).IfNone([]);

    internal Option<DataPoint> Closest(SKPoint local, PhysicalAxis along, float reach, Func<Vector2, bool> admitted) {
        int last = _drawn.First + _drawn.Count;
        Option<(int Start, int End)> reached = along == PhysicalAxis.Horizontal && float.IsFinite(reach) && frame.Rectilinear
            ? frame.Valued([new SKPoint(local.X - reach, local.Y), new SKPoint(local.X + reach, local.Y)])
                .Filter(static points => points.ForAll(Figure.Placeable)).Map(points => {
                    int left = bars.Values.IndexAt(bars.Domain, points[0].X) / _drawn.Stride;
                    int right = bars.Values.IndexAt(bars.Domain, points[1].X) / _drawn.Stride;
                    return (int.Max(_drawn.First, int.Min(left, right)), int.Min(last, int.Max(left, right) + 1));
                })
            : None;
        (int start, int end) = reached.IfNone((_drawn.First, last));
        return (along == PhysicalAxis.Horizontal ? At(local).Map(static bar => bar.Datum).Find(datum => admitted(datum.Value)) : None)
            || toSeq(from column in Enumerable.Range(start, int.Max(0, end - start))
                     from bar in From(column * _drawn.Stride)
                     where admitted(bar.Datum.Value)
                     let point = frame.Point(bar.Datum.Value)
                     orderby float.Abs(along.Of(local) - along.Of(point)), float.Abs(along.Cross.Of(local) - along.Cross.Of(point))
                     select bar.Datum).Head;
    }
}
