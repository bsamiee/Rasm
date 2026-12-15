using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DrawingSubject(GeometryBase Geometry) {
    public Transform Xform { get; init; } = Transform.Identity;

    public bool OccludingSections { get; init; }

    public Seq<Plane> Clips { get; init; }

    public static Seq<Plane> ClipsOf(ClippingPlaneSurface surface)
        => (surface.Plane, surface.PlaneDepthEnabled) switch {
            (var shown, true) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis), shown with { Origin = shown.Origin + (surface.PlaneDepth * shown.Normal) }],
            (var shown, false) => [new Plane(shown.Origin, shown.YAxis, shown.XAxis)],
        };
}

public sealed record HiddenLineShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<HiddenLine> Lines { get; init; }

    public Seq<(Point3d At, HiddenLineDrawingPoint.Visibility Visibility, Option<int> Subject, ComponentIndex Component, Option<int> Clip)> Points { get; init; }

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

    public IO<HiddenLineShapes> Run(Conditions conditions, Seq<DrawingSubject> subjects)
        => Products.OnGeometry(subjects.Map(static subject => subject.Geometry),
            (from lowered in Products.Each(subjects.Map((subject, index) => Lowered(subject.Geometry, index).Map(pieces => pieces.Map(piece => (Subject: subject, Index: index, Piece: piece)).Strict())))
             let rows = lowered.Flatten().Strict()
             from camera in use(() => new ViewportInfo(View))
             from bounded in Products.Accepted(() => camera.SetFrustumNearFar(rows.Fold(BoundingBox.Empty, static (box, row) => BoundingBox.Union(box, row.Piece.GetBoundingBox(row.Subject.Xform)))))
             let parameters = new HiddenLineDrawingParameters {
                 AbsoluteTolerance = conditions.Tolerances.Absolute,
                 Flatten = Flatten,
                 IncludeTangentEdges = TangentEdges,
                 IncludeTangentSeams = TangentSeams,
                 IncludeHiddenCurves = HiddenCurves,
                 OccludingSectionOption = OccludingSections,
             }
             from viewed in Products.Accepted(() => parameters.SetViewport(camera))
             from clipped in IO.lift(() => subjects.Bind(static subject => subject.Clips).Distinct().Iter(parameters.AddClippingPlane))
             from added in Products.Each(rows.Map(row => Products.Accepted(() =>
                 parameters.AddGeometryAndPlanes(row.Piece, row.Subject.Xform, row.Index, row.Subject.OccludingSections, [.. row.Subject.Clips]))))
             from token in cancelToken
             from drawing in Products.Acquired(Products.Of(() => HiddenLineDrawing.Compute(parameters, Threaded, conditions.Progress.ValueUnsafe(), token)))
             from rejoined in when(Rejoined, IO.lift(drawing.RejoinCompatibleVisible)).As()
             from shapes in Copied(drawing)
             select shapes).Bracket());

    private static IO<Seq<GeometryBase>> Lowered(GeometryBase geometry, int index)
        => geometry switch {
            SubD subd => Products.Acquired(IO.lift(static () => SubDToBrepOptions.Default)).Bind(options => Products.Acquired(Products.Of<GeometryBase>(() => subd.ToBrep(options)))).Map(static brep => Seq(brep)),
            TextDot dot => Products.Acquired(IO.lift(GeometryBase () => new Point(dot.Point))).Map(static point => Seq(point)),
            TextEntity text => Products.Acquired(Products.Many<GeometryBase>(text.Explode)),
            Dimension dimension => Products.Acquired(Products.Many(dimension.Explode)).Bind(pieces => Products.Each(pieces.Map(piece => Lowered(piece, index)))).Map(static pieces => pieces.Flatten().Strict()),
            AnnotationBase annotation => IO.fail<Seq<GeometryBase>>(Fault.Of(RhinoReason.Unsupported, annotation.ObjectType, index)),
            _ => IO.pure(Seq(geometry)),
        };

    // --- [COPIES]

    private static IO<HiddenLineShapes> Copied(HiddenLineDrawing drawing)
        => from rows in IO.lift(() => toSeq(drawing.Segments)
               .Choose(static segment => (segment.CurveGeometry, segment.ParentCurve) switch {
                   ( { } curve, { } parent) => Some((Curve: curve, Line: new HiddenLine(
                       segment.SegmentVisibility, parent.SilhouetteType, Subject(parent.SourceObject), parent.SourceObjectComponentIndex, Conversions.Present(parent.ClippingPlaneIndex),
                       segment.IsSceneSilhouette, toSeq(segment.CurveSideFills)))),
                   _ => None,
               })
               .Strict())
           from curves in Products.Transfer(rows.Map(static row => Products.Of(row.Curve.DuplicateCurve)))
           select new HiddenLineShapes(curves) {
               Lines = rows.Map(static row => row.Line).Strict(),
               Points = toSeq(drawing.Points).Map(static point => (point.Location, point.PointVisibility, Subject(point.SourceObject), point.SourceObjectComponentIndex,
                   Conversions.Present(point.ClippingPlaneIndex))).Strict(),
               WorldToDrawing = drawing.WorldToHiddenLine,
           };

    private static Option<int> Subject(HiddenLineDrawingObject? source) => Optional(source).Bind(static held => held.Tag is int index ? Some(index) : None);
}
