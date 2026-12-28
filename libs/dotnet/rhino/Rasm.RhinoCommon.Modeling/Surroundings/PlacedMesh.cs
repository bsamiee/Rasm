using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacedMesh(Seq<Mesh> Parts, Transform Placement) {
    public IO<Mesh> Joined(Tolerances tolerances)
        => Calls.OnGeometry([.. Parts], Scopes.Transfer(static () => new Mesh(), joined =>
            from appended in IO.lift(() => joined.Append(Parts))
            from aligned in Calls.Accepted(() => joined.Vertices.Align(tolerances.Absolute, onlyNaked: true, average: false) >= 0)
            from placed in unless(Placement.IsIdentity, Calls.Accepted(() => joined.Transform(Placement))).As()
            from turned in when(Placement.Determinant < 0d, IO.lift(() => joined.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true))).As()
            select joined));
}
