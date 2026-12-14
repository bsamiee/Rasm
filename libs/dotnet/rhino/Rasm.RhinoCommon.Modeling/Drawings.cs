using Rasm.RhinoCommon.Document.Units;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DrawingSubject(GeometryBase Geometry, object Tag) {
    public Transform Xform { get; init; } = Transform.Identity;

    public bool OccludingSections { get; init; }

    public Seq<Plane> Clips { get; init; }
}

[AdHocUnion<Point3d, Vector3d, ViewportInfo>(SkipToString = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SilhouetteFrame;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Drawings {

    // --- [CLIPS]

    public static Seq<Plane> Clips(ClippingPlaneSurface surface) {
        Plane shown = surface.Plane;
        Plane cut = new(shown.Origin, shown.YAxis, shown.XAxis);
        return surface.PlaneDepthEnabled ? Seq(cut, shown with { Origin = shown.Origin + (surface.PlaneDepth * shown.Normal) }) : Seq(cut);
    }

    // --- [HIDDEN_LINE]

    public static IO<HiddenLineDrawing> Draw(
        Tolerances tolerances, ViewportInfo viewport, Seq<DrawingSubject> subjects, Action<HiddenLineDrawingParameters> configure, bool multipleThreads, Option<IProgress<double>> progress)
        => (from lowered in Products.Each(subjects.Map(static (subject, index) => Lowered(subject.Geometry, index).Map(pieces => pieces.Map(piece => (Subject: subject, Piece: piece)).Strict())))
            let rows = lowered.Flatten().Strict()
            from parameters in (from camera in use(() => new ViewportInfo(viewport))
                                from bounded in Products.Accepted(() => camera.SetFrustumNearFar(rows.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Piece.GetBoundingBox(row.Subject.Xform)))))
                                select Configured(tolerances, camera, subjects, configure)).Bracket()
            from added in Products.Each(rows.Map(row => Products.Accepted(() => parameters.AddGeometryAndPlanes(row.Piece, row.Subject.Xform, row.Subject.Tag, row.Subject.OccludingSections, [.. row.Subject.Clips]))))
            from computed in IO.lift(env => HiddenLineDrawing.Compute(parameters, multipleThreads, progress.ValueUnsafe(), env.Token))
            from drawing in Products.Of(() => computed)
            select drawing).BracketFail();

    private static HiddenLineDrawingParameters Configured(Tolerances tolerances, ViewportInfo camera, Seq<DrawingSubject> subjects, Action<HiddenLineDrawingParameters> configure) {
        HiddenLineDrawingParameters made = new() { AbsoluteTolerance = tolerances.Absolute };
        configure(made);
        made.SetViewport(camera);
        subjects.Bind(static subject => subject.Clips).Distinct().Iter(made.AddClippingPlane);
        return made;
    }

    // Pieces stay alive with the drawing, which reads them for its whole life, and go with a failure alone.

    private static IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
        => geometry switch {
            SubD subd => use(static () => SubDToBrepOptions.Default).Bind(options => Products.Acquired(Products.Of<GeometryBase>(() => subd.ToBrep(options)))).Map(static brep => Seq(brep)),
            TextDot dot => use(GeometryBase () => new Point(dot.Point)).Map(static point => Seq(point)),
            TextEntity text => Products.Acquired(Products.Many<GeometryBase>(text.Explode)),
            Dimension dimension => Products.Acquired(Products.Many(dimension.Explode)).Bind(pieces => pieces.TraverseM(piece => Lowered(piece, index)).As()).Map(static pieces => pieces.Flatten()),
            AnnotationBase annotation => IO.fail<Seq<GeometryBase>>(Fault.Of(RhinoReason.Unsupported, annotation.ObjectType, index)),
            _ => IO.pure(Seq(geometry)),
        };

    // --- [SILHOUETTES]

    public static IO<Seq<Silhouette>> Silhouettes(Tolerances tolerances, GeometryBase subject, SilhouetteType silhouetteType, SilhouetteFrame frame, Seq<Plane> clips)
        => Traced(token => frame.Switch(
            (Subject: subject, Type: silhouetteType, Clips: clips, Tolerances: tolerances, Token: token),
            point3d: static (state, eye) => Silhouette.Compute(state.Subject, state.Type, eye, state.Tolerances.Absolute, state.Tolerances.Angle, state.Clips, state.Token),
            vector3d: static (state, direction) => Silhouette.Compute(state.Subject, state.Type, direction, state.Tolerances.Absolute, state.Tolerances.Angle, state.Clips, state.Token),
            viewportInfo: static (state, viewport) => Silhouette.Compute(state.Subject, state.Type, viewport, state.Tolerances.Absolute, state.Tolerances.Angle, state.Clips, state.Token)));

    public static IO<Seq<Silhouette>> DraftCurves(Tolerances tolerances, GeometryBase subject, double draftAngle, Vector3d pullDirection)
        => Traced(token => Silhouette.ComputeDraftCurve(subject, draftAngle, pullDirection, tolerances.Absolute, tolerances.Angle, token));

    private static IO<Seq<Silhouette>> Traced(Func<CancellationToken, Silhouette[]?> compute)
        => from computed in IO.lift(env => compute(env.Token))
           from silhouettes in IO.lift(Conversions.Required(computed, subject: nameof(Silhouette)))
           let traced = toSeq(silhouettes)
           from curves in Products.Each(traced.Map(static silhouette => Products.Maybe(() => silhouette.Curve)))
           select traced;
}
