using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshBoundary(Seq<int> Vertices, Polyline Outline) {
    public bool IsClosed => Outline.IsClosed;

    public double Length => Outline.Length;

    public static IO<Seq<MeshBoundary>> Of(Mesh mesh) => Operations.Detached(Seq(mesh), static held => IO.lift(() => Traced(held[0])));

    internal static Seq<MeshBoundary> Traced(Mesh mesh) {
        bool[] naked = mesh.GetNakedEdgePointStatus() ?? [];
        FrozenDictionary<Point3f, int> vertices = Enumerable.Range(0, naked.Length).Where(vertex => naked[vertex])
            .Select(vertex => (At: mesh.Vertices[vertex], Vertex: vertex)).DistinctBy(static row => row.At)
            .ToFrozenDictionary(static row => row.At, static row => row.Vertex);
        return Conversions.Rows(mesh.GetNakedEdges())
            .Map(outline => new MeshBoundary(toSeq(outline).Choose(point => vertices.TryGetValue((Point3f)point, out int vertex) ? Some(vertex) : None).Strict(), outline))
            .Filter(static boundary => boundary.Vertices.Count == boundary.Outline.Count).Strict();
    }

    internal bool Passes(Mesh mesh, int edge) {
        IndexPair ends = mesh.TopologyEdges.GetTopologyVertices(edge);
        Seq<int> places = Vertices.Map(mesh.TopologyVertices.TopologyVertexIndex).Strict();
        return places.Zip(places.Tail).Exists(side => (side.First == ends.I && side.Second == ends.J) || (side.First == ends.J && side.Second == ends.I));
    }

    internal Option<Seq<MeshFace>> Filled(Mesh mesh) {
        int start = mesh.TopologyVertices.TopologyVertexIndex(Vertices[0]);
        int end = mesh.TopologyVertices.TopologyVertexIndex(Vertices[1]);
        return from triangles in Optional(Outline.TriangulateClosedPolyline())
               let corners = toSeq(triangles).Map(face => Seq(face.A, face.B, face.C).Map(corner => corner % (Outline.Count - 1)).Strict()).Strict()
               from first in corners.Find(static triangle => Follows(triangle, 0, 1) || Follows(triangle, 1, 0))
               from beside in toSeq(mesh.TopologyEdges.GetConnectedFaces(mesh.TopologyEdges.GetEdgeIndex(start, end))).Head
               let turned = Follows(first, 0, 1) == Follows(toSeq(mesh.TopologyVertices.IndicesFromFace(beside)), start, end)
               select corners.Map(triangle => turned
                   ? new MeshFace(Vertices[triangle[0]], Vertices[triangle[2]], Vertices[triangle[1]])
                   : new MeshFace(Vertices[triangle[0]], Vertices[triangle[1]], Vertices[triangle[2]])).Strict();
    }

    private static bool Follows(Seq<int> corners, int start, int end) => Enumerable.Range(0, corners.Count).Any(at => corners[at] == start && corners[(at + 1) % corners.Count] == end);
}
