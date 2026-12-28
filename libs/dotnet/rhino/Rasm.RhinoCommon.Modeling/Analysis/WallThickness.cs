using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WallThickness([property: Range(double.Epsilon, double.MaxValue)] double Maximum) {
    public Option<double> SharpAngle { get; init; }

    public IO<Seq<MeshThicknessMeasurement>> Run(Seq<Mesh> meshes)
        => from limits in IO.lift((
               Fault.Unless(Maximum is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Maximum),
               SharpAngle.Traverse(static angle => Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle)).As()).Apply(static (_, _) => unit).As())
           from token in cancelToken
           from measured in Calls.OnGeometry([.. meshes], IO.lift(() => Conversions.Rows(SharpAngle.Match(
               Some: angle => Mesh.ComputeThickness(meshes, Maximum, angle, token),
               None: () => Mesh.ComputeThickness(meshes, Maximum, token)))))
           from completed in token.Active
           select measured;
}
