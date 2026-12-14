using System.Drawing;
using System.Runtime.Versioning;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class QuadSplit {
    public static readonly QuadSplit Default = new(0);
    public static readonly QuadSplit ShortDiagonal = new(1);
    public static readonly QuadSplit LongDiagonal = new(2);
    public static readonly QuadSplit MinimumArea = new(3);
    public static readonly QuadSplit MaximumArea = new(4);
    public static readonly QuadSplit MinimumNormalAngle = new(5);
    public static readonly QuadSplit MaximumNormalAngle = new(6);

    public Step<Mesh> Triangulate(Option<double> planarTolerance, Option<double> angleTolerance)
        => Step.Count<Mesh>(mesh => mesh.Faces.ConvertNonPlanarQuadsToTriangles(Conversions.Unset(planarTolerance), Conversions.Unset(angleTolerance), Key), static count => count >= 0);
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record FacePatch {
    public sealed record VertexEdge(ComponentIndex Vertex, int Edge) : FacePatch;

    public sealed record TwoEdges(int EdgeA, int EdgeB) : FacePatch;

    public sealed record ThreeVertices(ComponentIndex A, ComponentIndex B, ComponentIndex C) : FacePatch;

    private (Seq<ComponentIndex> Corners, Seq<int> Edges) Sides
        => Switch(
            vertexEdge: static patch => (Corners: Seq(patch.Vertex), Edges: Seq(patch.Edge)),
            twoEdges: static patch => (Corners: Seq<ComponentIndex>(), Edges: Seq(patch.EdgeA, patch.EdgeB)),
            threeVertices: static patch => (Corners: Seq(patch.A, patch.B, patch.C), Edges: Seq<int>()));

    public Step<Mesh> Patch
        => Step.Derived<Mesh>(mesh =>
            from held in IO.lift(() =>
                from corners in Products.Each(Sides.Corners, static (vertex, at) => vertex.ComponentIndexType is ComponentIndexType.MeshVertex or ComponentIndexType.MeshTopologyVertex
                    ? Fin.Succ(vertex)
                    : Fault.Of(RhinoReason.Mismatched, vertex.ComponentIndexType, at))
                from found in mesh.Within(corners + Sides.Edges.Map(static edge => new ComponentIndex(ComponentIndexType.MeshTopologyEdge, edge)))
                select found)
            from patched in Products.Accepted(() => mesh.PatchSingleFace(held))
            select mesh);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshEdits {

    // --- [REDUCTION]

    public static Step<Mesh> Reduce(Func<ReduceMeshParameters> parameters, bool threaded)
        => Step.Derived<Mesh>(mesh =>
            from fresh in IO.lift(parameters)
            from reduced in IO.lift(env => {
                fresh.CancelToken = env.Token;
                return mesh.Reduce(fresh, threaded);
            })
            from accepted in IO.lift(reduced ? Fin.Succ(unit) : Fault.Of(RhinoReason.Declined, nameof(Mesh.Reduce), inner: Conversions.Present(fresh.Error).Map(static report => Error.New(report))))
            select mesh);

    // --- [COMPONENTS]

    public static Step<Mesh> UnweldVertices(Seq<int> topologyVertices, bool modifyNormals)
        => Step.At<Mesh>(ComponentIndexType.MeshTopologyVertex, topologyVertices, (mesh, vertices) =>
            mesh.UnweldEdge(toSeq(vertices.Bind(vertex => toSeq(mesh.TopologyVertices.ConnectedEdges(vertex))).Distinct()), modifyNormals));

    public static Step<Mesh> Align(double distance, bool average, Seq<int> vertices)
        => Step.At<Mesh>(ComponentIndexType.MeshVertex, vertices, (mesh, held) => mesh.Vertices.Align(distance, average, Mask(mesh.Vertices.Count, held)) >= 0);

    public static Step<Mesh> Subdivide(Seq<int> faces)
        => Step.At<Mesh>(ComponentIndexType.MeshFace, faces, static (mesh, held) => mesh.Subdivide(held));

    public static Step<Mesh> DeleteFaces(Seq<int> faces, bool compactVertices)
        => Step.At<Mesh>(ComponentIndexType.MeshFace, toSeq(faces.Distinct()), (mesh, held) => mesh.Faces.DeleteFaces(held, compactVertices) == held.Count);

    internal static bool[] Mask(int count, Seq<int> held) {
        bool[] mask = new bool[count];
        held.Iter(index => mask[index] = true);
        return mask;
    }

    [SupportedOSPlatform("macos")]
    public static unsafe Step<Mesh> CollapseVertex(int topologyVertex, Option<int> into)
        => Step.Derived<Mesh>(mesh => Native.Made<Mesh>(mesh, (source, made) =>
            NativeMethods.rasm_rhino_modeling_mesh_collapse_vertex(source, topologyVertex, into.IfNone(-1), made)));

    [SupportedOSPlatform("macos")]
    public static unsafe Step<Mesh> WeldEdges(Seq<int> topologyEdges)
        => Step.Derived<Mesh>(mesh => Native.Made<Mesh>(mesh, (source, made) => {
            fixed (int* edges = topologyEdges.AsSpan())
                return NativeMethods.rasm_rhino_modeling_mesh_weld_edges(source, edges, (nuint)topologyEdges.Count, made);
        }));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Mesh> JoinWithAttributes(Seq<Mesh> meshes, Option<Seq<Color>> missingVertexColors = default)
        => Native.Made<Mesh>(meshes.Count, meshes.Map<GeometryBase>(static mesh => mesh), (_, made) => {
            using SimpleArrayMeshPointer inputs = new();
            meshes.Iter(mesh => inputs.Add(mesh, asConst: true));
            Seq<rasm_rhino_color> colors = missingVertexColors.IfNone(Seq<Color>())
                .Map(static color => new rasm_rhino_color { argb = unchecked((uint)color.ToArgb()) }).Strict();
            fixed (rasm_rhino_color* first = colors.AsSpan())
                return NativeMethods.rasm_rhino_modeling_mesh_join((void*)inputs.ConstPointer(), first, (nuint)colors.Count, (void**)made);
        });
}
