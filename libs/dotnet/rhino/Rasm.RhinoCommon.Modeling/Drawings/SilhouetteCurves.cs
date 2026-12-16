using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union SilhouetteEye(ViewportInfo, Point3d, Vector3d);

public sealed record SilhouetteShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<(SilhouetteType Kind, ComponentIndex Component)> Kinds { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SilhouetteCurves : IOperation<GeometryBase, SilhouetteShapes> {
    public sealed record Seen(SilhouetteEye Eye, SilhouetteType Kinds) : SilhouetteCurves {
        public Seq<Plane> Clips { get; init; }
    }
    public sealed record Draft(Vector3d Pull, double Angle) : SilhouetteCurves;

    public IO<SilhouetteShapes> Run(Conditions conditions, GeometryBase source)
        => Products.OnGeometry([source],
            from token in cancelToken
            from traced in IO.lift(() => Conversions.Required(this switch {
                Seen { Eye: ViewportInfo view } seen => Silhouette.Compute(source, seen.Kinds, view, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, seen.Clips, token),
                Seen { Eye: Point3d eye } seen => Silhouette.Compute(source, seen.Kinds, eye, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, seen.Clips, token),
                Seen { Eye: Vector3d direction } seen => Silhouette.Compute(source, seen.Kinds, direction, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, seen.Clips, token),
                Draft draft => Silhouette.ComputeDraftCurve(source, draft.Angle, draft.Pull, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, token),
            }, subject: nameof(Silhouette)))
            let kept = toSeq(traced).Filter(static silhouette => silhouette.Curve is not null).Strict()
            from curves in Products.Many(() => kept.Map(static silhouette => silhouette.Curve), required: false)
            select new SilhouetteShapes(curves) { Kinds = kept.Map(static silhouette => (silhouette.SilhouetteType, silhouette.GeometryComponentIndex)).Strict() });
}

public sealed record MeshOutlines(Plane Plane) : IOperation<Mesh, Shapes<PolylineCurve>> {
    public Option<ViewportInfo> View { get; init; }

    public IO<Shapes<PolylineCurve>> Run(Conditions conditions, Mesh source)
        => Products.OnGeometry([source], IO.lift(() => Conversions.Required(View.Match(Some: view => source.GetOutlines(view, Plane), None: () => source.GetOutlines(Plane)), subject: nameof(Mesh.GetOutlines))
            .Map(static outlines => new Shapes<PolylineCurve>(toSeq(outlines).Map(static outline => new PolylineCurve(outline)).Strict()))));
}
