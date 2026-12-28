using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MeshSelection {
    public sealed record FaceLoop(int Face, Seq<int> Chosen) : MeshSelection;

    public sealed record EdgeRidge(int Edge, Seq<int> Chosen) : MeshSelection;

    public bool Iterative { get; init; }

    public IO<Seq<int>> Extended(Mesh mesh) {
        Fin<Seq<int>> Extend(ComponentIndexType kind, Seq<int> chosen, int next, Func<int[], int, bool, int[]> grow)
            => mesh.Within(kind, chosen.Add(next)).Map(_ => Conversions.Rows(grow([.. chosen], next, Iterative)));

        return Calls.OnGeometry([mesh], IO.lift(() => this switch {
            FaceLoop loop => Extend(ComponentIndexType.MeshFace, loop.Chosen, loop.Face, mesh.ExtendSelectionByFaceLoop),
            EdgeRidge ridge => Extend(ComponentIndexType.MeshTopologyEdge, ridge.Chosen, ridge.Edge, mesh.ExtendSelectionByEdgeRidge),
        }));
    }
}
