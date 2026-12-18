using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union SilhouetteEye(ViewportInfo, Point3d, Vector3d);

public readonly union OutlineProjection(Plane, RhinoViewport, (ViewportInfo View, Plane Plane));

public sealed record SilhouetteShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(SilhouetteType Kind, ComponentIndex Component)> Kinds { get; init; }
}

public closed record SilhouetteCurves : IOperation<GeometryBase, SilhouetteShapes> {
    public sealed record Seen(SilhouetteEye Eye, SilhouetteType Kinds) : SilhouetteCurves {
        public Seq<Plane> Clips { get; init; }
    }
    public sealed record Draft(Vector3d Pull, double Angle) : SilhouetteCurves;

    public IO<SilhouetteShapes> Run(Conditions conditions, GeometryBase source) {
        Tolerances tolerances = conditions.Tolerances;
        return Calls.OnGeometry([source],
            (from token in cancelToken
             from active in DrawingProgress.Active(token)
             from valid in IO.lift(() => this switch {
                 Draft draft => Fault.Unless(draft.Pull.IsValid && !draft.Pull.IsZero && RhinoMath.IsValidDouble(draft.Angle), RhinoReason.Invalid, draft),
                 Seen seen => Fault.Unless(seen.Eye switch {
                     Point3d eye => eye.IsValid,
                     Vector3d direction => direction.IsValid && !direction.IsZero,
                     ViewportInfo view => view.IsValidCamera,
                 }, RhinoReason.Invalid, seen.Eye)
                     .Bind(_ => Calls.Each(seen.Clips, static (plane, index) => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane, index)).Map(static _ => unit)),
             })
             from traced in Scopes.Acquired(IO.lift(() => Conversions.Required(this switch {
                 Seen { Eye: ViewportInfo view } seen => Silhouette.Compute(source, seen.Kinds, view, tolerances.Absolute, tolerances.Angle, seen.Clips, token),
                 Seen { Eye: Point3d eye } seen => Silhouette.Compute(source, seen.Kinds, eye, tolerances.Absolute, tolerances.Angle, seen.Clips, token),
                 Seen { Eye: Vector3d direction } seen => Silhouette.Compute(source, seen.Kinds, direction, tolerances.Absolute, tolerances.Angle, seen.Clips, token),
                 Draft draft => Silhouette.ComputeDraftCurve(source, draft.Angle, draft.Pull, tolerances.Absolute, tolerances.Angle, token),
             }, subject: nameof(Silhouette))), static held => IO.lift(() => {
                 foreach (Silhouette silhouette in held)
                     silhouette.Curve?.Dispose();
             }))
             from completed in DrawingProgress.Active(token)
             let rows = toSeq(traced).Choose(static silhouette => Optional(silhouette.Curve)
                 .Map(curve => (Curve: curve, Kind: (silhouette.SilhouetteType, silhouette.GeometryComponentIndex)))).Strict()
             from checkedCurves in IO.lift(() => Calls.Each(rows, static (row, index) => Fault.Unless(row.Curve.IsValid, RhinoReason.Invalid, row.Kind, index)))
             select new SilhouetteShapes(rows.Map(static row => row.Curve).Strict()) {
                 Kinds = rows.Map(static row => row.Kind).Strict(),
                 Sources = rows.Map(static _ => Seq(0)).Strict(),
             }).BracketFail());
    }
}

public sealed record MeshOutlines(OutlineProjection Projection) : IOperation<Mesh, Shapes<PolylineCurve>> {
    public IO<Shapes<PolylineCurve>> Run(Conditions conditions, Mesh source) {
        IO<Shapes<PolylineCurve>> outlines =
            from token in cancelToken
            from active in DrawingProgress.Active(token)
            from valid in IO.lift(() => Fault.Unless(Projection switch {
                Plane plane => plane.IsValid,
                ValueTuple<ViewportInfo, Plane> view => view.Item1.IsValidCamera && view.Item1.IsValidFrustum && view.Item2.IsValid,
                RhinoViewport viewport => viewport.IsValidCamera && viewport.IsValidFrustum,
            }, RhinoReason.Invalid, Projection))
            from polylines in IO.lift(() => Conversions.Required(Projection switch {
                Plane plane => source.GetOutlines(plane),
                ValueTuple<ViewportInfo, Plane> view => source.GetOutlines(view.Item1, view.Item2),
                RhinoViewport viewport => source.GetOutlines(viewport),
            }, subject: nameof(Mesh.GetOutlines)))
            from completed in DrawingProgress.Active(token)
            from curves in Scopes.Transfer(toSeq(polylines).Map(line => DrawingProgress.Active(token) >> Calls.Of(() => new PolylineCurve(line))))
            select new Shapes<PolylineCurve>(curves) { Sources = curves.Map(static _ => Seq(0)).Strict() };
        return Projection is RhinoViewport ? outlines.OnMainThread : Calls.OnGeometry([source], outlines);
    }
}
