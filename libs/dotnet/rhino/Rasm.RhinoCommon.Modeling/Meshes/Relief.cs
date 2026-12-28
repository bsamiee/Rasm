using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Relief(MeshDisplacementInfo, ScalarField, MeshField) {
    internal IO<Unit> Raise(Mesh mesh)
        => this switch {
            ScalarField field => MeshField.Of(mesh, MeshVertexSpace.TopologyVertex, field).Bind(heights => Raised(mesh, heights)),
            MeshField heights => Raised(mesh, heights),
            MeshDisplacementInfo => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(Mesh.WithDisplacement))),
            null => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(Relief))),
        };

    private static IO<Unit> Raised(Mesh mesh, MeshField heights)
        => from counted in IO.lift(() => Fault.Unless(heights.Space.Count(mesh) == heights.Values.Count, RhinoReason.Mismatched, (heights.Space, heights.Values.Count)))
           from ready in Calls.Accepted(() => mesh.Normals.Count == mesh.Vertices.Count || mesh.Normals.ComputeNormals())
           from token in cancelToken
           from moved in IO.lift(() => Moved(mesh, heights, token))
           from written in IO.lift(() => Write(mesh, moved))
           from rebuilt in IO.lift(mesh.RebuildNormals)
           select unit;

    private static unsafe Point3d[] Moved(Mesh mesh, MeshField heights, CancellationToken token) {
        Point3d[] points = mesh.Vertices.ToPoint3dArray();
        MeshTopologyVertexList places = mesh.TopologyVertices;
        int count = places.Count;
        using MeshUnsafeLock data = mesh.GetUnsafeLock(writable: false);
        Vector3f* normals = data.NormalVector3fArray(out _);
        _ = Parallel.For(0, count, new ParallelOptions { CancellationToken = token }, place => {
            int[] corners = places.MeshVertexIndices(place);
            Vector3d outward = corners.Aggregate(Vector3d.Zero, (sum, corner) => sum + normals[corner]);
            double height = heights.Space == MeshVertexSpace.TopologyVertex ? heights.Values[place] : corners.Average(corner => heights.Values[corner]);
            Vector3d move = double.IsFinite(height) && outward.Unitize() ? outward * height : Vector3d.Zero;
            foreach (int corner in corners) points[corner] += move;
        });
        return points;
    }

    private static unsafe void Write(Mesh mesh, Point3d[] points) {
        bool precise = mesh.Vertices.UseDoublePrecisionVertices;
        mesh.Vertices.UseDoublePrecisionVertices = true;
        using (MeshUnsafeLock data = mesh.GetUnsafeLock(writable: true)) points.CopyTo(new Span<Point3d>(data.VertexPoint3dArray(out int count), count));
        mesh.Vertices.UseDoublePrecisionVertices = precise;
    }
}
