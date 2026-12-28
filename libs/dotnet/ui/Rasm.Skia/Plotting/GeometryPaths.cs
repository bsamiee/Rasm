using System.Numerics;
using NetTopologySuite.Geometries;

namespace Rasm.Skia.Plotting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryPaths {
    extension(Geometry geometry) {
        public Seq<Figure.Path> Paths
            => geometry switch {
                { IsEmpty: true } => [],
                Polygon polygon => [new Figure.Path(Vertices(polygon.ExteriorRing)) { Closed = true, Holes = toSeq(polygon.InteriorRings).Map(Vertices) }],
                LineString line => [new Figure.Path(Vertices(line)) { Closed = line.IsClosed }],
                GeometryCollection collection => toSeq(collection.Geometries).Bind(static member => member.Paths),
                _ => [],
            };
    }

    private static Seq<Vector2> Vertices(LineString line)
        => toSeq(Range(0, line.NumPoints - (line.IsClosed ? 1 : 0)))
            .Map(index => new Vector2((float)line.CoordinateSequence.GetX(index), (float)line.CoordinateSequence.GetY(index))).Strict();
}
