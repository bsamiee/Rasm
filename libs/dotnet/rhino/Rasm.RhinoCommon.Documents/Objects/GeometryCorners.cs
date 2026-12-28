using System.ComponentModel;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryCorners {
    extension(GeometryBase geometry) {
        [Description("Vertices of a solid, a surface or a mesh, and the ends and middle of a curve. Each stays at its place in the list however the geometry is moved")]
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

        [Description("Whether the geometry still has corners read from it earlier, once they are moved as it was. A shape edited by hand has others")]
        public bool KeepsCorners(Seq<Point3d> corners, Transform motion, double tolerance = 0d) {
            Seq<Point3d> held = geometry.Corners;
            return held.Count == corners.Count && held.Zip(corners).ForAll(pair => pair.First.DistanceTo(motion * pair.Second)
                <= tolerance + RhinoMath.ZeroTolerance * (1d + pair.First.DistanceTo(Point3d.Origin)));
        }
    }
}
