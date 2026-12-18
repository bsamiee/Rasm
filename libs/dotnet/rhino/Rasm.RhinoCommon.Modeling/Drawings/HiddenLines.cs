using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DrawingSubject(GeometryBase Geometry) {
    public Transform Xform { get; init; } = Transform.Identity;

    public bool OccludingSections { get; init; }

    public Seq<Plane> Clips { get; init; }

    public static Seq<Plane> ClipsOf(ClippingPlaneSurface surface)
        => (surface.Plane, surface.PlaneDepthEnabled) switch {
            (var shown, true) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis), shown with { Origin = shown.Origin + surface.PlaneDepth * shown.Normal }],
            (var shown, false) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis)],
        };
}

public sealed record HiddenLineShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<HiddenLine> Lines { get; init; }

    public Seq<(Point3d At, HiddenLineDrawingPoint.Visibility Visibility, Option<int> Subject, ComponentIndex Component, Option<int> Clip)> Points { get; init; }

    public Seq<Plane> Clips { get; init; }

    public Seq<int> Parents { get; init; }

    public FrozenDictionary<int, (Option<double> Seam, Seq<double> Parameters, bool Projecting)> Partitions { get; init; }
        = FrozenDictionary<int, (Option<double>, Seq<double>, bool)>.Empty;

    public Transform WorldToDrawing { get; init; }

    public BoundingBox VisibleBounds { get; init; } = BoundingBox.Empty;

    public BoundingBox Bounds { get; init; } = BoundingBox.Empty;
}

public sealed record HiddenLines(ViewportInfo View) : IOperation<Seq<DrawingSubject>, HiddenLineShapes> {
    public bool Flatten { get; init; } = true;

    public bool TangentEdges { get; init; }

    public bool TangentSeams { get; init; }

    public bool HiddenCurves { get; init; }

    public bool OccludingSections { get; init; }

    public bool Threaded { get; init; } = true;

    public bool Rejoined { get; init; }

    public bool FitDepth { get; init; } = true;

    public Seq<Plane> Clips { get; init; }

    // --- [RUN]

    public IO<HiddenLineShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects)
        => Draw(conditions, subjects, (drawing, clips, perspective) => Read(drawing, clips, perspective, None));

    internal IO<HiddenLineShapes> Project(Conditions conditions, Seq<DrawingSubject> subjects, Plane plane)
        => Draw(conditions, subjects, (drawing, clips, perspective) => Read(drawing, clips, perspective, Some(plane)));

    private IO<T> Draw<T>(Conditions conditions, Seq<DrawingSubject> subjects, Func<HiddenLineDrawing, Seq<Plane>, bool, IO<T>> read) {
        IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
            => geometry switch {
                SubD subd => Scopes.Acquired(new BrepConversion().Run(conditions, subd))
                    .Map(static converted => converted.Geometry),
                BrepFace face => BrepForm(() => face.DuplicateFace(duplicateMeshes: false)),
                Surface surface => BrepForm(surface.ToBrep),
                TextDot dot => Scopes.Acquired(Calls.Of<GeometryBase>(() => new Point(dot.Point))).Map(static point => Seq(point)),
                TextEntity text => Scopes.Acquired(Calls.Many<GeometryBase>(text.Explode)),
                Dimension dimension => Scopes.Acquired(Calls.Many(dimension.Explode))
                    .Bind(pieces => Calls.Each(pieces.Map(piece => Lowered(piece, index))))
                    .Map(static pieces => pieces.Flatten().Strict()),
                AnnotationBase annotation => IO.fail<Seq<GeometryBase>>(Fault.Of(RhinoReason.Unsupported, annotation.ObjectType, index)),
                _ => IO.pure(Seq(geometry)),
            };

        return Calls.OnGeometry(subjects.Map(static subject => subject.Geometry),
            (from token in cancelToken
             from started in DrawingProgress.Active(token)
             from present in IO.lift(Fault.Unless(!subjects.IsEmpty, RhinoReason.Missing, nameof(DrawingSubject)))
             from transforms in IO.lift(() => Calls.Each(subjects, static (subject, index) => Fault.Unless(
                 subject.Xform.IsAffine && subject.Xform.TryGetInverse(out _), RhinoReason.Invalid, subject.Xform, index)))
             let global = Clips.Distinct().Strict()
             let clips = (global + subjects.Bind(static subject => subject.Clips)).Distinct().Strict()
             from valid in IO.lift(() => Calls.Each(clips, static (clip, index) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index)))
             let selective = clips.Count > global.Count
             from lowered in subjects.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                 from active in DrawingProgress.Active(token)
                 from pieces in Lowered(row.Subject.Geometry, row.Index)
                 let local = selective ? (global + row.Subject.Clips).Distinct().ToList() : null
                 select (row.Subject, row.Index, Pieces: pieces, Clips: local))
             from nonempty in IO.lift(Fault.Unless(lowered.Exists(static row => !row.Pieces.IsEmpty), RhinoReason.Missing, nameof(DrawingSubject)))
             from camera in use(() => new ViewportInfo(View))
             from bounded in FitDepth
                 ? Calls.Accepted(() => camera.SetFrustumNearFar(lowered.Fold(BoundingBox.Empty, static (box, row) => row.Pieces.Fold(box,
                     (held, piece) => BoundingBox.Union(held, piece.GetBoundingBox(row.Subject.Xform))))))
                 : IO.lift(Fault.Unless(camera.IsValidCamera && camera.IsValidFrustum, RhinoReason.Invalid, nameof(View)))
             let parameters = new HiddenLineDrawingParameters {
                 AbsoluteTolerance = conditions.Tolerances.Absolute,
                 Flatten = Flatten,
                 IncludeTangentEdges = TangentEdges,
                 IncludeTangentSeams = TangentSeams,
                 IncludeHiddenCurves = HiddenCurves,
                 OccludingSectionOption = OccludingSections,
             }
             from viewed in IO.lift(() => parameters.SetViewport(camera))
             from clipped in IO.lift(() => clips.Iter(parameters.AddClippingPlane))
             from added in IO.lift(() => Calls.Each(lowered, (row, _) => Calls.Each(row.Pieces, (piece, _) => Fault.Unless(
                 Added(parameters, piece, row.Subject.Xform, row.Index, OccludingSections || row.Subject.OccludingSections, row.Clips),
                 RhinoReason.Unsupported, piece.ObjectType, row.Index))))
             from ready in DrawingProgress.Active(token)
             from drawing in Scopes.Acquired(IO.lift(Fin<HiddenLineDrawing> () =>
                 HiddenLineDrawing.Compute(parameters, Threaded, conditions.Progress.ValueUnsafe(), token) is { } computed
                     ? computed
                     : token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(RhinoReason.Declined, nameof(HiddenLines))))
             from completed in DrawingProgress.Active(token)
             from rejoined in when(Rejoined, IO.lift(drawing.RejoinCompatibleVisible)).As()
             from result in read(drawing, clips, camera.IsPerspectiveProjection)
             select result).Bracket());
    }

    private static IO<Seq<GeometryBase>> BrepForm(Func<Brep> convert)
        => Scopes.Acquired(Calls.Of(convert)).Map(static brep => Seq<GeometryBase>(brep));

    private static bool Added(HiddenLineDrawingParameters parameters, GeometryBase geometry, Transform placement, int index, bool occluding, List<Plane>? clips)
        => clips is null ? parameters.AddGeometry(geometry, placement, index, occluding)
            : parameters.AddGeometryAndPlanes(geometry, placement, index, occluding, clips);

    private static IO<HiddenLineShapes> Read(HiddenLineDrawing drawing, Seq<Plane> clips, bool perspective, Option<Plane> projection)
        => from token in cancelToken
           let modelToDrawing = drawing.WorldToHiddenLine
           from placement in IO.lift(() => projection.Match(
               Some: plane => Conversions.Required(Conversions.Present(modelToDrawing.TryGetInverse(out Transform inverse), inverse), subject: modelToDrawing)
                   .Map(undo => Transform.Translation(plane.ClosestPoint(undo * Point3d.Origin) - undo * Point3d.Origin) * undo),
               None: () => Fin.Succ(Transform.Identity)))
           let points = toSeq(drawing.Points).Map(point => (projection.IsSome ? projection.IfNone(Plane.Unset).ClosestPoint(placement * point.Location) : point.Location,
               point.PointVisibility, Subject(point.SourceObject),
               point.SourceObjectComponentIndex, ClipIndex(point.ClippingPlaneIndex, clips.Count, perspective))).Strict()
           let candidates = projection.IsNone ? toSeq(drawing.Segments) : toSeq(drawing.Segments).Filter(static segment =>
               segment.SegmentVisibility is HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Hidden)
           from segments in IO.lift(() => Calls.Each(candidates, static (segment, index) =>
               Conversions.Required(segment.ParentCurve, index, nameof(segment.ParentCurve)).Map(parent => (Segment: segment, Parent: parent, parent.Index))))
           let rows = projection.IsNone ? segments : segments.Filter(static row => !row.Parent.SilhouetteType.HasFlag(SilhouetteType.SectionCut)).Strict()
           let parents = rows.DistinctBy(static row => row.Index).ToFrozenDictionary(static row => row.Index, row => (
               row.Parent.SilhouetteType, Subject: Subject(row.Parent.SourceObject), row.Parent.SourceObjectComponentIndex,
               Clip: ClipIndex(row.Parent.ClippingPlaneIndex, clips.Count, perspective),
               Partition: (Conversions.Present(row.Parent.OriginalDomainStart), toSeq(row.Parent.Parameters).Strict(), row.Parent.IsProjecting)))
           let lines = rows.Map(row => {
               var parent = parents[row.Index];
               return new HiddenLine(row.Segment.SegmentVisibility, parent.SilhouetteType, parent.Subject, parent.SourceObjectComponentIndex,
                   parent.Clip, row.Segment.IsSceneSilhouette, toSeq(row.Segment.CurveSideFills).Strict());
           }).Strict()
           let visibleBounds = drawing.BoundingBox(includeHidden: false)
           let bounds = drawing.BoundingBox(includeHidden: true)
           from curves in Scopes.Transfer(rows.Map(row => DrawingProgress.Active(token) >> Scopes.Transfer(
               Calls.Of(row.Segment.CurveGeometry.DuplicateCurve), copy => placement.IsIdentity
                   ? IO.pure(copy) : Calls.Accepted(() => copy.Transform(placement)).Map(_ => copy))))
           select new HiddenLineShapes(curves) {
               Lines = lines,
               Sources = lines.Map(static line => line.Subject.ToSeq()).Strict(),
               Points = points,
               Clips = clips,
               Parents = rows.Map(static row => row.Index).Strict(),
               Partitions = parents.ToFrozenDictionary(static row => row.Key, static row => row.Value.Partition),
               WorldToDrawing = projection.Map(Transform.PlanarProjection).IfNone(modelToDrawing),
               VisibleBounds = placement.IsIdentity ? visibleBounds : TransformBounds(placement, visibleBounds),
               Bounds = placement.IsIdentity ? bounds : TransformBounds(placement, bounds),
           };

    private static BoundingBox TransformBounds(Transform placement, BoundingBox bounds)
        => bounds.IsValid ? new BoundingBox(bounds.GetCorners().Select(point => placement * point)) : BoundingBox.Empty;

    private static Option<int> ClipIndex(int nativeIndex, int count, bool perspective) {
        const int perspectiveFrustumPlanes = 5;
        int index = nativeIndex - (perspective ? perspectiveFrustumPlanes : 0);
        return Conversions.Present(index >= 0 && index < count, index);
    }

    private static Option<int> Subject(HiddenLineDrawingObject? source) => source?.Tag is int index ? Some(index) : None;
}
