using Rasm.Drafting;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Projections {

    // --- [DRAWING]

    public static IO<Seq<Guid>> Draw(RhinoDoc doc, HiddenLineDrawing drawing, LineGroup lines, Transform placement, ObjectAttributes attributes, Seq<ClippingPlaneObject> clippers)
        => (from styles in toSeq(LineRole.Items).TraverseM(role => Styled(doc, lines, role, attributes).Map(style => (Role: role, Style: style))).As().Map(static held => toHashMap(held))
            let tolerance = attributes.Space is ActiveSpace.PageSpace ? doc.PageAbsoluteTolerance : doc.ModelAbsoluteTolerance
            from segments in IO.lift(() => toSeq(drawing.Segments).Strict())
            from strokes in segments.Choose(segment => Role(segment).Map(role => (Segment: segment, Style: styles[role]))).TraverseM(stroke =>
                Placed(stroke.Segment.CurveGeometry, placement).Bind(curve => Added(doc, curve, stroke.Style)).Bracket()).As()
            from hatches in toSeq(segments.Choose(Cut).GroupBy(static cut => (cut.Source, cut.Plane)))
                .TraverseM(cut => Sectioned(doc, cut.Key.Source, clippers.At(cut.Key.Plane), toSeq(cut).Map(static held => held.Curve), placement, attributes, tolerance)).As()
            select strokes + hatches.Flatten()).Bracket();

    private static Option<(RhinoObject Source, int Plane, Curve Curve)> Cut(HiddenLineDrawingSegment segment)
        => segment switch {
            {
                ParentCurve: { SilhouetteType: SilhouetteType.SectionCut, SourceObject.Tag: RhinoObject source } parent,
                SegmentVisibility: HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Duplicate,
            } => (source, parent.ClippingPlaneIndex, segment.CurveGeometry),
            _ => None,
        };

    private static Option<LineRole> Role(HiddenLineDrawingSegment segment)
        => (segment.SegmentVisibility, segment.ParentCurve?.SilhouetteType) switch {
            (HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.SectionCut) => LineRole.Cut,
            (HiddenLineDrawingSegment.Visibility.Visible, SilhouetteType.Tangent or SilhouetteType.TangentProjects or SilhouetteType.NonSilhouetteTangent) => LineRole.Tangent,
            (HiddenLineDrawingSegment.Visibility.Visible, _) => LineRole.Outline,
            (HiddenLineDrawingSegment.Visibility.Hidden, _) => LineRole.Hidden,
            _ => None,
        };

    private static IO<ObjectAttributes> Styled(RhinoDoc doc, LineGroup lines, LineRole role, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           let width = lines.Width(role.Weight)
           from linetype in (role.Type == LineType.Continuous ? (LinetypeRef)new LinetypeRef.Continuous() : new LinetypeRef.Row(Linetypes.Name(role.Type, width))).Resolve(doc)
           from styled in IO.lift(() => {
               (held.LinetypeSource, held.LinetypeIndex, held.PlotWeightSource, held.PlotWeight) =
                   (ObjectLinetypeSource.LinetypeFromObject, linetype, ObjectPlotWeightSource.PlotWeightFromObject, PlotWeight.Of(width).ToHost());
           })
           select held;

    private static IO<Curve> Placed(Curve source, Transform placement)
        => from copy in use(Products.Of(source.DuplicateCurve))
           from moved in Products.Accepted(() => copy.Transform(placement))
           select copy;

    private static IO<Guid> Added(RhinoDoc doc, GeometryBase geometry, ObjectAttributes attributes)
        => IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, attributes))));

    // --- [SECTIONS]

    private static IO<Seq<Guid>> Sectioned(
        RhinoDoc doc, RhinoObject source, Option<ClippingPlaneObject> clipper, Seq<Curve> cuts, Transform placement, ObjectAttributes attributes, double tolerance)
        => (from style in clipper.Traverse(held => use(Products.Of(() => source.Attributes.ComputedSectionStyle(doc, held.Attributes, computeColors: true, Guid.Empty)))).As()
            let fill = from held in style
                       from index in Conversions.Present(held.HatchIndex != RhinoMath.UnsetIntIndex, held.HatchIndex)
                       select (Index: index, Rotation: held.HatchRotationRadians, held.HatchScale)
            from added in fill.Traverse(hatching =>
                from placed in cuts.TraverseM(cut => Placed(cut, placement)).As()
                from loops in Products.Acquired(Products.Many(() => Curve.JoinCurves(placed, tolerance)))
                from hatches in Products.Acquired(Products.Many(() => Hatch.Create(loops.Filter(static loop => loop.IsClosed), hatching.Index, hatching.Rotation, hatching.HatchScale, tolerance), required: false))
                from ids in hatches.TraverseM(hatch => Added(doc, hatch, attributes)).As()
                select ids).As()
            select added.ToSeq().Flatten()).Bracket();
}
