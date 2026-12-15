using System.Numerics;
using NetTopologySuite.Geometries;
using SkiaSharp;

namespace Rasm.UI.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Topology {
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
}
