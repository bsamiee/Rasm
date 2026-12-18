using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CloudHalves(Option<PointCloud> Above, Option<PointCloud> Below) : Shapes {
    public override Seq<GeometryBase> Geometry => (Above.ToSeq() + Below.ToSeq()).Map(static GeometryBase (half) => half).Strict();
}

public sealed record CloudCut(Plane Plane) : IOperation<PointCloud, CloudHalves> {
    public IO<CloudHalves> Run(Conditions conditions, PointCloud cloud)
        => Calls.OnGeometry([cloud], IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane)).Bind(_ =>
            Calls.Many<PointCloud>(() => cloud.Split(Plane, out PointCloud? above, out PointCloud? below) ? [above, below] : null)
                .Map(static parts => new CloudHalves(parts[0], parts[1]))
            | @catch(static error => error.Only(RhinoReason.Missing), _ => cloud.AsReadOnlyListOfPoints()
                .Select(point => Plane.DistanceTo(point) > 0d).Distinct().Take(2).ToArray() switch {
                    [] => IO.pure(new CloudHalves(None, None)),
                    [true] => Calls.Copied(cloud).Map(static copy => new CloudHalves(copy, None)),
                    [false] => Calls.Copied(cloud).Map(static copy => new CloudHalves(None, copy)),
                    _ => IO.fail<CloudHalves>(Fault.Of(RhinoReason.Declined, Plane)),
                })));
}
