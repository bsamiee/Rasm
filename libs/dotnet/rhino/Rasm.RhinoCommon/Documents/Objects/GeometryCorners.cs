using Rhino;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryCorners {
    extension(GeometryBase geometry) {
        public Seq<Point3d> Corners {
            get {
                using GeometryBase? converted = geometry switch {
                    Extrusion extrusion => extrusion.ToBrep(splitKinkyFaces: true),
                    Curve curve and not NurbsCurve => curve.ToNurbsCurve(),
                    Surface surface and not NurbsSurface => surface.ToNurbsSurface(),
                    _ => null,
                };
                return (converted ?? geometry) switch {
                    Brep brep => toSeq(brep.Vertices.Select(static vertex => vertex.Location)).Strict(),
                    Mesh mesh => toSeq(mesh.Vertices.ToPoint3dArray()),
                    SubD subd => toSeq(subd.Vertices.Select(static vertex => vertex.ControlNetPoint)).Strict(),
                    NurbsCurve curve => toSeq(curve.Points.Select(static point => point.Location)).Strict(),
                    NurbsSurface surface => toSeq(surface.Points.Select(static point => point.Location)).Strict(),
                    PointCloud cloud => Conversions.Rows(cloud.GetPoints()),
                    Point point => [point.Location],
                    _ => [],
                };
            }
        }

        public bool KeepsCorners(Seq<Point3d> corners, Transform motion, double tolerance = 0d) {
            Seq<Point3d> held = geometry.Corners;
            return !held.IsEmpty && held.Count == corners.Count && held.Zip(corners).ForAll(pair => pair.First.DistanceTo(motion * pair.Second)
                <= tolerance + RhinoMath.ZeroTolerance * (1d + pair.First.DistanceTo(Point3d.Origin)));
        }
    }
}
