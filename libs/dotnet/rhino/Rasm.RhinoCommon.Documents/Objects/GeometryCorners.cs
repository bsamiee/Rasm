using Rhino;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryCorners {
    extension(GeometryBase geometry) {
        public Seq<Point3d> Corners {
            get {
                using Brep? walls = geometry is Extrusion extrusion ? extrusion.ToBrep(splitKinkyFaces: true) : null;
                return (walls ?? geometry) switch {
                    Brep brep => toSeq(brep.Vertices.Select(static vertex => vertex.Location)).Strict(),
                    Mesh mesh => toSeq(mesh.Vertices.ToPoint3dArray()),
                    Curve curve => [curve.PointAtStart, curve.PointAt(curve.Domain.Mid), curve.PointAtEnd],
                    Point point => [point.Location],
                    _ => [],
                };
            }
        }

        public bool KeepsCorners(Seq<Point3d> corners, Transform motion, double tolerance = 0d) {
            Seq<Point3d> held = geometry.Corners;
            return held.Count == corners.Count && held.Zip(corners).ForAll(pair => pair.First.DistanceTo(motion * pair.Second)
                <= tolerance + RhinoMath.ZeroTolerance * (1d + pair.First.DistanceTo(Point3d.Origin)));
        }
    }
}
