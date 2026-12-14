using Rasm.Drafting;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Projections {

    // --- [DRAWING]

    public static IO<Seq<Guid>> Draw(RhinoDoc doc, HiddenLineDrawing drawing, LineGroup lines, Transform placement, ObjectAttributes attributes, Seq<ClippingPlaneObject> clippers)
        => (from styles in toSeq(LineRole.Items).MapM(role => Styled(doc, lines, role, attributes).Map(style => (Role: role, Style: style))).Map(static held => toHashMap(held))
            from segments in IO.lift(() => toSeq(drawing.Segments).Strict())
            from strokes in segments.Choose(segment => Role(segment).Map(role => (Segment: segment, Style: styles[role]))).MapM(stroke =>
                Placed(stroke.Segment.CurveGeometry, placement).Bind(curve => Added(doc, curve, stroke.Style)).Bracket())
            from hatches in toSeq(segments.Choose(Cut).GroupBy(static cut => (cut.Source, cut.Plane)))
                .MapM(cut => Sectioned(doc, cut.Key.Source, clippers.At(cut.Key.Plane), toSeq(cut).Map(static held => held.Curve).Strict(), placement, attributes))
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

    private static IO<Seq<Guid>> Sectioned(RhinoDoc doc, RhinoObject source, Option<ClippingPlaneObject> clipper, Seq<Curve> cuts, Transform placement, ObjectAttributes attributes)
        => (from style in clipper.Traverse(held => use(Products.Of(() => source.Attributes.ComputedSectionStyle(doc, held.Attributes, computeColors: true, Guid.Empty)))).As()
            from fill in style.Traverse(held => Filled(doc, held, attributes).Map(filled => filled.Map(fill => (Style: held, fill.Pattern, fill.Attributes)))).As()
            from added in fill.Flatten().Traverse(filled =>
                from loops in Products.Acquired(Products.Many(() => Curve.JoinCurves(cuts, doc.ModelAbsoluteTolerance)))
                from hatches in Products.Acquired(Products.Many(() => Hatch.Create(
                    loops.Filter(static loop => loop.IsClosed), filled.Pattern, filled.Style.HatchRotationRadians, filled.Style.HatchScale, doc.ModelAbsoluteTolerance), required: false))
                from ids in hatches.MapM(hatch => Placed(doc, hatch, placement, filled.Attributes))
                select ids).As()
            select added.ToSeq().Flatten()).Bracket();

    private static IO<Guid> Placed(RhinoDoc doc, Hatch hatch, Transform placement, ObjectAttributes attributes)
        => Products.Accepted(() => hatch.Transform(placement)) >> IO.lift(() => hatch.ScalePattern(placement)) >> Added(doc, hatch, attributes);

    private static IO<Option<(int Pattern, ObjectAttributes Attributes)>> Filled(RhinoDoc doc, SectionStyle style, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           from pattern in (Conversions.Present(style.HatchIndex), style.BackgroundFillMode) switch {
               ( { IsSome: true } hatched, SectionBackgroundFillMode.SolidColor) => IO.lift(() => {
                   (held.HatchBackgroundFillColor, held.HatchBackgroundFillPrintColor) = (style.BackgroundFillColor, style.BackgroundFillPrintColor);
                   return hatched;
               }),
               ( { IsSome: true } hatched, _) => IO.pure(hatched),
               (_, SectionBackgroundFillMode.SolidColor) =>
                   from solid in HatchPatterns.FromDefaults(doc, HatchPattern.Defaults.Solid.Name)
                   from colored in IO.lift(() => {
                       (held.ColorSource, held.ObjectColor, held.PlotColorSource, held.PlotColor) = (
                           ObjectColorSource.ColorFromObject, style.BackgroundFillColor,
                           style.BackgroundFillPrintColor.IsEmpty ? ObjectPlotColorSource.PlotColorFromDisplay : ObjectPlotColorSource.PlotColorFromObject, style.BackgroundFillPrintColor);
                   })
                   select Some(solid),
               _ => IO.pure(Option<int>.None),
           }
           select pattern.Map(index => (index, held));
}
