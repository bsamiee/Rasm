using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public sealed record Outline(OutlineProjection Onto) : SilhouetteCurves;

    public IO<SilhouetteShapes> Run(Conditions conditions, GeometryBase source) {
        Tolerances tolerances = conditions.Tolerances;
        IO<SilhouetteShapes> traced =
            (from token in cancelToken
             from active in token.Active
             from sighted in IO.lift(() => Fault.Unless(this switch { Seen seen => seen.Eye.Value, Draft draft => draft.Pull, Outline outline => outline.Onto.Value } switch {
                 Point3d eye => eye.IsValid,
                 Vector3d direction => direction.IsValid && !direction.IsZero,
                 ViewportInfo view => view.IsValidCamera,
                 Plane plane => plane.IsValid,
                 ValueTuple<ViewportInfo, Plane> view => view.Item1.IsValidCamera && view.Item1.IsValidFrustum && view.Item2.IsValid,
                 RhinoViewport viewport => viewport.IsValidCamera && viewport.IsValidFrustum,
                 _ => false,
             } && (this is not Draft drafted || RhinoMath.IsValidDouble(drafted.Angle)), RhinoReason.Invalid, this))
             from meshed in IO.lift(Fault.Unless(this is not Outline || source is Mesh, RhinoReason.Mismatched, source.ObjectType))
             from clipped in IO.lift(() => Calls.Each(this is Seen shown ? shown.Clips : [], static (plane, index) => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane, index)))
             from rows in Scopes.Captured(() => (this, source) switch {
                 (Seen { Eye: ViewportInfo view } seen, _) => Kinded(Silhouette.Compute(source, seen.Kinds, view, tolerances.Absolute, tolerances.Angle, seen.Clips, token)),
                 (Seen { Eye: Point3d eye } seen, _) => Kinded(Silhouette.Compute(source, seen.Kinds, eye, tolerances.Absolute, tolerances.Angle, seen.Clips, token)),
                 (Seen { Eye: Vector3d direction } seen, _) => Kinded(Silhouette.Compute(source, seen.Kinds, direction, tolerances.Absolute, tolerances.Angle, seen.Clips, token)),
                 (Draft draft, _) => Kinded(Silhouette.ComputeDraftCurve(source, draft.Angle, draft.Pull, tolerances.Absolute, tolerances.Angle, token)),
                 (Outline { Onto: Plane plane }, Mesh mesh) => Outlined(mesh.GetOutlines(plane)),
                 (Outline { Onto: ValueTuple<ViewportInfo, Plane> view }, Mesh mesh) => Outlined(mesh.GetOutlines(view.Item1, view.Item2)),
                 (Outline { Onto: RhinoViewport viewport }, Mesh mesh) => Outlined(mesh.GetOutlines(viewport)),
                 _ => None,
             }, static made => made.ToSeq().Flatten().Map(static row => row.Curve).AsEnumerable())
             from completed in token.Active
             from held in IO.lift(Conversions.Required(rows, subject: nameof(Silhouette)))
             from checkedCurves in IO.lift(() => Calls.Each(held, static (row, index) => Fault.Unless(row.Curve.IsValid, RhinoReason.Invalid, (row.Kind, row.Component), index)))
             select new SilhouetteShapes(held.Map(static row => row.Curve).Strict()) {
                 Kinds = held.Map(static row => (row.Kind, row.Component)).Strict(),
                 Sources = held.Map(static _ => Seq(0)).Strict(),
             }).BracketFail();
        return this is Outline { Onto: RhinoViewport } ? traced.OnMainThread : Calls.OnGeometry([source], traced);
    }

    private static Option<Seq<(Curve Curve, SilhouetteType Kind, ComponentIndex Component)>> Kinded(Silhouette[]? made)
        => Optional(made).Map(static held => toSeq(held).Choose(static silhouette => Optional(silhouette.Curve)
            .Map(curve => (Curve: curve, Kind: silhouette.SilhouetteType, Component: silhouette.GeometryComponentIndex))).Strict());

    private static Option<Seq<(Curve Curve, SilhouetteType Kind, ComponentIndex Component)>> Outlined(Polyline[]? made)
        => Optional(made).Map(static held => toSeq(held).Map(static line => (Curve: (Curve)new PolylineCurve(line), Kind: SilhouetteType.Boundary, Component: ComponentIndex.Unset)).Strict());
}
