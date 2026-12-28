using System.Numerics;
using Rasm.Skia.Editing;
using SkiaSharp;

namespace Rasm.Skia.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure) {
    public Seq<int> Sources { get; init; }

    internal static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect) {
        SKPoint center = new(rect.MidX, rect.MidY);
        return frame.Rectilinear
            ? from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
              from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
              from region in Figure.Region.Spanning(new SKRect(low.X, low.Y, high.X, high.Y))
              from at in frame.Valued(center)
              select new Arranged(key, at, weight, region)
            : Outlined(frame, key, weight, center, new Figure.Path([rect.Location, new(rect.Right, rect.Top), new(rect.Right, rect.Bottom), new(rect.Left, rect.Bottom)]) {
                Closed = true,
            });
    }

    internal static Option<Arranged> Outlined(PlotFrame frame, Key key, float weight, SKPoint center, Figure.Path outline)
        => from at in frame.Valued(center)
           from path in frame.Valued(outline)
           select new Arranged(key, at, weight, path);

    internal static Vector2 Circled(float turn, float radius) {
        (float sine, float cosine) = float.SinCosPi(2f * turn);
        return new Vector2(cosine, sine) * radius;
    }
}

public sealed record Network(Seq<Arranged> Nodes, Seq<Arranged> Links) {
    public Option<Figure.Path> Hull { get; init; }
}
