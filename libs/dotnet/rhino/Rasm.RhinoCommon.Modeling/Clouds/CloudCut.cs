using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CloudHalves(Option<PointCloud> Above, Option<PointCloud> Below) : Shapes<PointCloud>(Above.ToSeq() + Below.ToSeq());

public sealed record CloudCut(Plane Plane) : IOperation<PointCloud, CloudHalves> {
    public IO<CloudHalves> Run(Conditions conditions, PointCloud cloud)
        => from cut in IO.lift(() => (Answered: cloud.Split(Plane, out PointCloud? above, out PointCloud? below), Above: above, Below: below))
           from halves in (cut.Above, cut.Below, cloud.Count) switch {
               (null, null, 0) => IO.pure(Seq(Option<PointCloud>.None, None)),
               (null, null, _) => Products.Copied(cloud).Map(copy => Plane.DistanceTo(cloud[0].Location) switch {
                   > 0d => Seq(Some(copy), None),
                   _ => Seq(None, Some(copy)),
               }),
               _ => Products.Transfer(Seq(Products.Maybe(() => cut.Above), Products.Maybe(() => cut.Below))),
           }
           select new CloudHalves(halves[0], halves[1]);
}
