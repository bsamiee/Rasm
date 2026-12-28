using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CloudHalves(Option<PointCloud> Above, Option<PointCloud> Below) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Above.ToSeq(), .. Below.ToSeq()];
}

public sealed record CloudCut(Plane Plane) : IOperation<PointCloud, CloudHalves> {
    public IO<CloudHalves> Run(Conditions conditions, PointCloud cloud)
        => Operations.Abandonable(Seq(cloud), held => IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane)).Bind(_ =>
            Shapes<PointCloud>.Accepted(() => (held[0].Split(Plane, out PointCloud? above, out PointCloud? below), [above, below]), Plane)
                .Map(static parts => new CloudHalves(parts[0], parts[1]))
            | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined), _ => held[0].AsReadOnlyListOfPoints()
                .Select(point => Plane.DistanceTo(point) > 0d).Distinct().Take(2).ToArray() switch {
                    [] => IO.pure(new CloudHalves(None, None)),
                    [true] => Calls.Copied(held[0]).Map(static copy => new CloudHalves(copy, None)),
                    [false] => Calls.Copied(held[0]).Map(static copy => new CloudHalves(None, copy)),
                    _ => IO.fail<CloudHalves>(Fault.Of(RhinoReason.Declined, Plane)),
                })));
}
