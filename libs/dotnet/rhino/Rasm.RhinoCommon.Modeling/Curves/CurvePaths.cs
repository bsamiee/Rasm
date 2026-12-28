using Rasm.Geometry.Paths;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurvePaths {
    extension(Curve curve) {
        public IO<VectorSubpath> Subpath(Tolerances tolerances, Plane frame)
            => Calls.OnGeometry([curve], (
                from valid in IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
                from flat in Scopes.Acquired(Calls.Of(() => Curve.ProjectToPlane(curve, frame)))
                from parted in Scopes.Acquired(Calls.Maybe(() => flat.Simplify(
                    CurveSimplifyOptions.SplitAtFullyMultipleKnots | CurveSimplifyOptions.RebuildLines | CurveSimplifyOptions.RebuildArcs, tolerances.Absolute, tolerances.Angle)))
                from path in IO.lift(parted.IfNone(flat).ToParametric(tolerances.Absolute, frame)
                    .Bind(shape => VectorSubpath.Of(shape, tolerances.Absolute).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, frame))))
                select path).Bracket());
    }
}
