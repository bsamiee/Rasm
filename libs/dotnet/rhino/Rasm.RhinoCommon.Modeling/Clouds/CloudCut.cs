using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Clouds;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CloudHalves(Option<PointCloud> Above, Option<PointCloud> Below) : Shapes<PointCloud>(Above.ToSeq() + Below.ToSeq());

public sealed record CloudCut(Plane Plane) : IOperation<PointCloud, CloudHalves> {
    public IO<CloudHalves> Run(Conditions conditions, PointCloud cloud)
        => from cut in IO.lift(() => (Divided: cloud.Split(Plane, out PointCloud? above, out PointCloud? below), Above: above, Below: below))
           from halves in (cut.Divided, cloud.Count) switch {
               (true, _) => Products.Transfer(Seq(Products.Maybe(() => cut.Above), Products.Maybe(() => cut.Below))),
               (false, 0) => IO.pure(Seq(Option<PointCloud>.None, None)),
               (false, _) => Products.Copied(cloud).Map(copy => Plane.DistanceTo(cloud[0].Location) switch {
                   >= 0d => Seq(Some(copy), None),
                   _ => Seq(None, Some(copy)),
               }),
           }
           select new CloudHalves(halves[0], halves[1]);
}
