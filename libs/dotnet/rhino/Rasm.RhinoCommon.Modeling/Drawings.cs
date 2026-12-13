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

    public static Seq<Plane> Clips(ClippingPlaneSurface surface)
        => new Plane(surface.Plane.Origin, surface.Plane.YAxis, surface.Plane.XAxis) switch {
            var cut => surface.PlaneDepthEnabled
                ? Seq(cut, new Plane(cut.Origin - (surface.PlaneDepth * cut.Normal), cut.YAxis, cut.XAxis))
                : Seq(cut),
        };

    // --- [HIDDEN_LINE]

    public static IO<HiddenLineDrawing> Draw(
        Tolerances tolerances, ViewportInfo viewport, Seq<DrawingSubject> subjects, Action<HiddenLineDrawingParameters> configure, bool multipleThreads, Option<IProgress<double>> progress)
        => from lowered in Products.Each(subjects.Map(static (subject, index) => Lowered(subject.Geometry, index).Map(pieces => pieces.Map(piece => (Subject: subject, Piece: piece)).Strict())))
           let rows = lowered.Flatten()
           from camera in Products.Of(() => new ViewportInfo(viewport))
           from bounded in Products.Accepted(() => camera.SetFrustumNearFar(rows.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Piece.GetBoundingBox(row.Subject.Xform)))))
           from parameters in IO.lift(() => {
               HiddenLineDrawingParameters made = new() { AbsoluteTolerance = tolerances.Absolute };
               configure(made);
               made.SetViewport(camera);
               subjects.Bind(static subject => subject.Clips).Distinct().Iter(plane => made.AddClippingPlane(plane));
               return made;
           })
           from added in Products.Each(rows.Map(row => Products.Accepted(() => parameters.AddGeometryAndPlanes(row.Piece, row.Subject.Xform, row.Subject.Tag, row.Subject.OccludingSections, [.. row.Subject.Clips]))))
           from computed in IO.lift(env => HiddenLineDrawing.Compute(parameters, multipleThreads, progress.ValueUnsafe(), env.Token))
           from drawing in Products.Of(() => computed)
           select drawing;

    private static IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
        => geometry switch {
            SubD subd =>
                from options in use(static () => SubDToBrepOptions.Default)
                from brep in Products.Of(() => subd.ToBrep(options))
                select Seq<GeometryBase>(brep),
            TextDot dot => Products.Of<GeometryBase>(() => new Point(dot.Point)).Map(static point => Seq(point)),
            TextEntity text => Products.Many<GeometryBase>(text.Explode),
            Dimension dimension => Products.Many(dimension.Explode).Bind(pieces => Products.Each(pieces.Map(piece => Lowered(piece, index)))).Map(static pieces => pieces.Flatten()),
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
           from traced in Products.Each(toSeq(silhouettes).Map(static silhouette => Products.Maybe(() => silhouette.Curve).Map(_ => silhouette)))
           select traced;
}
