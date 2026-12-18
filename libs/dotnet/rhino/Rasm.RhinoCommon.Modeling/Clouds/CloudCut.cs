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
        => Calls.OnGeometry([cloud],
            from valid in IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane))
            from cut in IO.lift(() => (Split: cloud.Split(Plane, out PointCloud? above, out PointCloud? below), Above: above, Below: below))
            from halves in cut switch {
                (true, { } above, { } below) => Scopes.Transfer(Seq(Calls.Of(() => above), Calls.Of(() => below)))
                    .Map(static parts => new CloudHalves(parts[0], parts[1])),
                _ when cloud.Count is 0 => IO.pure(new CloudHalves(None, None)),
                _ => IO.lift(() => {
                    bool positive = Plane.DistanceTo(cloud.PointAt(0)) > 0d;
                    return Fault.Unless(cloud.AsReadOnlyListOfPoints().Skip(1).All(point => (Plane.DistanceTo(point) > 0d) == positive),
                        RhinoReason.Declined, Plane).Map(_ => positive);
                }).Bind(positive => Calls.Copied(cloud).Map(copy => positive ? new CloudHalves(copy, None) : new CloudHalves(None, copy))),
            }
            select halves);
}
