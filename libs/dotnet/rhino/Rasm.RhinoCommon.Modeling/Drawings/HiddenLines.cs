using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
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
}

public sealed record HiddenLines(ViewportInfo View) : IOperation<Seq<DrawingSubject>, HiddenLineShapes> {
    public bool Flatten { get; init; } = true;

    public bool TangentEdges { get; init; }

    public bool TangentSeams { get; init; }

    public bool HiddenCurves { get; init; }

    public bool OccludingSections { get; init; }

    public bool Threaded { get; init; } = true;

    public bool Rejoined { get; init; }

    // --- [RUN]

    public IO<HiddenLineShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects) {
        IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
            => geometry switch {
                SubD subd => Scopes.Acquired(new BrepConversion().Run(conditions, subd))
                    .Map(static converted => converted.Geometry),
                TextDot dot => Scopes.Acquired(Calls.Of<GeometryBase>(() => new Point(dot.Point))).Map(static point => Seq(point)),
                TextEntity text => Scopes.Acquired(Calls.Many<GeometryBase>(text.Explode)),
                Dimension dimension => Scopes.Acquired(Calls.Many(dimension.Explode))
                    .Bind(pieces => Calls.Each(pieces.Map(piece => Lowered(piece, index))))
                    .Map(static pieces => pieces.Flatten().Strict()),
                AnnotationBase annotation => IO.fail<Seq<GeometryBase>>(Fault.Of(RhinoReason.Unsupported, annotation.ObjectType, index)),
                _ => IO.pure(Seq(geometry)),
            };

        return Calls.OnGeometry(subjects.Map(static subject => subject.Geometry),
            (from present in IO.lift(Fault.Unless(!subjects.IsEmpty, RhinoReason.Missing, nameof(DrawingSubject)))
             from transforms in IO.lift(Calls.Each(subjects, static (subject, index) => Fault.Unless(subject.Xform.IsValid, RhinoReason.Invalid, subject.Xform, index)))
             from lowered in Calls.Each(subjects.Map((subject, index) =>
                 Lowered(subject.Geometry, index).Map(pieces => pieces.Map(piece => (Subject: subject, Index: index, Piece: piece)).Strict())))
             let rows = lowered.Flatten().Strict()
             let clips = subjects.Bind(static subject => subject.Clips).Distinct().Strict()
             from valid in IO.lift(Calls.Each(clips, static (clip, index) => Fault.Unless(clip.IsValid, RhinoReason.Invalid, clip, index)))
             from camera in use(() => new ViewportInfo(View))
             let bounds = rows.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Piece.GetBoundingBox(row.Subject.Xform)))
             from bounded in Calls.Accepted(() => camera.SetFrustumNearFar(bounds))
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
             from added in IO.lift(Calls.Each(rows, (row, _) => Fault.Unless(
                 parameters.AddGeometryAndPlanes(row.Piece, row.Subject.Xform, row.Index, OccludingSections || row.Subject.OccludingSections, [.. row.Subject.Clips]),
                 RhinoReason.Unsupported, row.Piece.ObjectType, row.Index)))
             from token in cancelToken
             from drawing in Scopes.Acquired(IO.lift(Fin<HiddenLineDrawing> () =>
                 HiddenLineDrawing.Compute(parameters, Threaded, conditions.Progress.ValueUnsafe(), token) is { } computed
                     ? computed
                     : token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(RhinoReason.Declined, nameof(HiddenLines))))
             from rejoined in when(Rejoined, IO.lift(drawing.RejoinCompatibleVisible)).As()
             let transform = drawing.WorldToHiddenLine
             let points = toSeq(drawing.Points).Map(static point => (point.Location, point.PointVisibility, Subject(point.SourceObject),
                 point.SourceObjectComponentIndex, Conversions.Present(point.ClippingPlaneIndex))).Strict()
             from segments in IO.lift(Calls.Each(toSeq(drawing.Segments), static (segment, index) =>
                 Conversions.Required(segment.ParentCurve, index, nameof(segment.ParentCurve)).Map(parent => (Segment: segment, Parent: parent, parent.Index))))
             let unique = toSeq(segments.DistinctBy(static row => row.Index)).Strict()
             let parents = unique.ToFrozenDictionary(static row => row.Index, static row => (
                 row.Parent.SilhouetteType, Subject(row.Parent.SourceObject), row.Parent.SourceObjectComponentIndex, Conversions.Present(row.Parent.ClippingPlaneIndex)))
             let lines = segments.Map(row => {
                 (SilhouetteType kind, Option<int> subject, ComponentIndex component, Option<int> clip) = parents[row.Index];
                 return new HiddenLine(row.Segment.SegmentVisibility, kind, subject, component,
                     clip, row.Segment.IsSceneSilhouette, toSeq(row.Segment.CurveSideFills).Strict());
             }).Strict()
             from curves in Scopes.Transfer(segments.Map(static row => Calls.Of(row.Segment.CurveGeometry.DuplicateCurve)))
             select new HiddenLineShapes(curves) {
                 Lines = lines,
                 Sources = lines.Map(static line => line.Subject.ToSeq()).Strict(),
                 Points = points,
                 Clips = clips,
                 Parents = segments.Map(static row => row.Index).Strict(),
                 Partitions = unique.ToFrozenDictionary(static row => row.Index, static row => (
                     Conversions.Present(row.Parent.OriginalDomainStart), toSeq(row.Parent.Parameters).Strict(), row.Parent.IsProjecting)),
                 WorldToDrawing = transform,
             }).Bracket());
    }

    private static Option<int> Subject(HiddenLineDrawingObject? source) => source?.Tag is int index ? Some(index) : None;
}
