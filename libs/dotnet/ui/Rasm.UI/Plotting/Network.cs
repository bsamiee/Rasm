using System.Numerics;
using Rasm.UI.Editing;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure) {
    internal static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect)
        => from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
           from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
           from region in Figure.Region.Spanning(low.X, high.X, low.Y, high.Y)
           select new Arranged(key, Vector2.Lerp(low, high, 0.5f), weight, region);

    internal static Vector2 Circled(float turn, float radius) => Pointed(float.SinCosPi(2f * turn)) * radius;

    private static Vector2 Pointed((float Sin, float Cos) turn) => new(turn.Cos, turn.Sin);
}

public sealed record Network(Seq<Arranged> Nodes, Seq<Arranged> Links) {
    public Option<Figure.Path> Hull { get; init; }
}
