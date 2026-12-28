using System.Numerics;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Observation(Key Key, Func<View> Face) {
    public Func<View> Face { get; init => (field, Plotted) = (value, None); } = Face;
    public Option<Figure> Plotted { get; private init; }
    public Option<string> Name { get; init; }
    public Option<Vector2> At { get; init; }
    public Option<SKRect> Bounds { get; init; }
    public Option<double> Value { get; init; }
    public Option<(Key From, Key To)> Joins { get; init; }
    public Seq<int> Sources { get; init; }
    public Option<Func<View>> Tip { get; init; }

    public Observation(Key key, Figure figure) : this(key, () => new View.Mark(figure)) => Plotted = figure;

    // --- [LAYOUT]

    internal static Option<Observation> Rectangle(PlotFrame frame, Key key, float value, SKRect rect) {
        SKPoint center = new(rect.MidX, rect.MidY);
        return frame.Rectilinear
            ? from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
              from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
              from region in Figure.Region.Spanning(new SKRect(low.X, low.Y, high.X, high.Y))
              from at in frame.Valued(center)
              select new Observation(key, region) { At = at, Value = (double)value }
            : Outlined(frame, key, value, center, new Figure.Path([rect.Location, new(rect.Right, rect.Top), new(rect.Right, rect.Bottom), new(rect.Left, rect.Bottom)]) {
                Closed = true,
            });
    }

    internal static Option<Observation> Outlined(PlotFrame frame, Key key, float value, SKPoint center, Figure.Path outline)
        => from at in frame.Valued(center)
           from path in frame.Valued(outline)
           select new Observation(key, path) { At = at, Value = (double)value };

    // --- [EXTENT]

    internal Option<SKRect> Extent
        => Bounds.Map(static box => box.Standardized).Filter(SpatialIndex.Finite)
            || At.Filter(Figure.Placeable).Map(static at => new SKRect(at.X, at.Y, at.X, at.Y));

    internal Option<Vector2> Center => At.Filter(Figure.Placeable) || Extent.Map(static box => new Vector2(box.MidX, box.MidY));

    internal Reach Reached(PhysicalAxis along)
        => Plotted.Map(figure => figure.Reached(along))
            .IfNone(() => Extent.Map(box => Reach.Of(along.Of(box.Location), along.End(box))).IfNone(Reach.Empty));
}
