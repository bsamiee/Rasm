using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union OutlineProjection(Plane, RhinoViewport, (ViewportInfo View, Plane Plane));

public sealed record MeshOutlines(OutlineProjection Projection) : IOperation<Mesh, Shapes<PolylineCurve>> {
    public IO<Shapes<PolylineCurve>> Run(Conditions conditions, Mesh source) {
        IO<Shapes<PolylineCurve>> outlines =
            from token in cancelToken
            from active in token.Active
            from valid in IO.lift(() => Fault.Unless(Projection switch {
                Plane plane => plane.IsValid,
                ValueTuple<ViewportInfo, Plane> view => view.Item1.IsValidCamera && view.Item1.IsValidFrustum && view.Item2.IsValid,
                RhinoViewport viewport => viewport.IsValidCamera && viewport.IsValidFrustum,
                null => false,
            }, RhinoReason.Invalid, Projection))
            from polylines in IO.lift(() => Conversions.Required(Projection switch {
                Plane plane => source.GetOutlines(plane),
                ValueTuple<ViewportInfo, Plane> view => source.GetOutlines(view.Item1, view.Item2),
                RhinoViewport viewport => source.GetOutlines(viewport),
            }, subject: nameof(Mesh.GetOutlines)))
            from completed in token.Active
            from curves in Scopes.Transfer(toSeq(polylines).Map(line => token.Active >> Calls.Of(() => new PolylineCurve(line))))
            select new Shapes<PolylineCurve>(curves) { Sources = curves.Map(static _ => Seq(0)).Strict() };
        return Projection is RhinoViewport ? outlines.OnMainThread : Calls.OnGeometry([source], outlines);
    }
}
