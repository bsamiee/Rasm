using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContactLines : IOperation<(Seq<PlacedMesh> Subject, Seq<PlacedMesh> Neighbors), Shapes<Curve>> {
    public IO<Shapes<Curve>> Run(Conditions conditions, (Seq<PlacedMesh> Subject, Seq<PlacedMesh> Neighbors) scene)
        => (from subject in Scopes.Acquired(Scopes.Transfer(scene.Subject.Map(body => body.Joined(conditions.Tolerances))))
            from lines in Scopes.Transfer(scene.Neighbors.Map((neighbor, index) => Between(conditions, subject, neighbor)
                .MapFail(error => Fault.Contextualize(error, RhinoReason.Declined, nameof(scene.Neighbors), index))))
            select Shapes<Curve>.Sourced(lines, static curves => new Shapes<Curve>(curves))).Bracket();

    private static IO<Seq<Curve>> Between(Conditions conditions, Seq<Mesh> subject, PlacedMesh neighbor)
        => (from body in Scopes.Acquired(neighbor.Joined(conditions.Tolerances))
            from crossed in new MeshCrossing { Overlaps = true }.Run(conditions, new Sets<Mesh>.Between(subject, [body]))
            select toSeq(crossed.Geometry.OfType<Curve>()).Strict()).Bracket();
}
