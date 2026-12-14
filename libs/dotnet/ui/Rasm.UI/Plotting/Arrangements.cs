using System.Numerics;
using NetTopologySuite.Geometries;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Arranged(Key Key, Vector2 At, float Weight, Figure Figure);

public sealed record Network(Seq<Arranged> Nodes, Seq<Arranged> Links) {
    public Option<Figure.Path> Hull { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Arrangements {

    // --- [GEOMETRY]

    extension(Geometry geometry) {
        public Seq<Figure.Path> Paths
            => geometry switch {
                Polygon polygon => [new Figure.Path(polygon.ExteriorRing.Vertices) { Closed = true, Holes = toSeq(polygon.InteriorRings).Map(static ring => ring.Vertices) }],
                LineString line => [new Figure.Path(line.Vertices) { Closed = line.IsClosed }],
                GeometryCollection collection => toSeq(collection.Geometries).Bind(static member => member.Paths),
                _ => [],
            };
    }

    extension(LineString line) {
        internal Seq<Vector2> Vertices => toSeq(line.IsClosed ? line.Coordinates[..^1] : line.Coordinates).Map(static at => new Vector2((float)at.X, (float)at.Y));
    }

    extension(SKPoint at) {
        internal Coordinate Coordinate => new(at.X, at.Y);
    }

    // --- [FRAMES]

    private static Option<Seq<Vector2>> Unframed(PlotFrame frame, SKPoint[] pixels) => frame.Valued(pixels).Map(static values => toSeq(values));

    private static Option<Arranged> Rectangle(PlotFrame frame, Key key, float weight, SKRect rect)
        => from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
           from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
           from region in Figure.Region.Spanning(low.X, high.X, low.Y, high.Y)
           select new Arranged(key, Vector2.Lerp(low, high, 0.5f), weight, region);

    private static Vector2 Circled(float turn, float radius) {
        (float sin, float cos) = float.SinCosPi(2f * turn);
        return new Vector2(cos, sin) * radius;
    }
}
