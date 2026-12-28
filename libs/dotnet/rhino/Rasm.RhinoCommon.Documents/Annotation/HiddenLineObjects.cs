using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DrawnCurve(Curve Curve, Option<LineRole> Role) {
    public Option<StrokeStyle> Stroke { get; init; }

    public Option<(RhinoObject Source, ClippingPlaneObject Clipper)> Section { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HiddenLineObjects {

    // --- [DRAWING]

    public static IO<Seq<Guid>> Draw(
        RhinoDoc doc, Seq<DrawnCurve> curves, LineGroup lineGroup, Transform placement, ObjectAttributes attributes,
        Seq<(Point3d At, LineRole Role)> points = default, Option<Guid> viewport = default)
        => Commits.Commit(doc, nameof(Draw),
            (from valid in IO.lift(Fault.Unless(placement.IsValid, RhinoReason.Invalid, placement))
             let drawn = curves.Choose(curve => curve.Role.Map(role => (curve.Curve, curve.Section, Stroke: curve.Stroke.IfNone(() => lineGroup.Stroke(role))))).Strict()
             let cuts = toSeq(curves.Choose(static curve => curve.Section.Map(section => (Section: section, curve.Curve)))
                 .GroupBy(static cut => cut.Section, static cut => cut.Curve)).Strict()
             let cutStroke = lineGroup.Stroke(LineRole.Cut)
             let strokes = (drawn.Map(static curve => curve.Stroke) + points.Map(point => lineGroup.Stroke(point.Role))
                 + (cuts.IsEmpty ? Seq<StrokeStyle>() : Seq(cutStroke))).Distinct().Strict()
             from styles in strokes.MapM(stroke => Styled(doc, stroke, attributes).Map(style => (stroke, style)))
             let byStroke = toHashMap(styles)
             from sections in cuts.MapM(cut =>
                 from style in use(Calls.Of(() => cut.Key.Source.Attributes.ComputedSectionStyle(
                     doc, cut.Key.Clipper.Attributes, computeColors: true, viewport.IfNone(attributes.ViewportId))))
                 from boundary in BoundaryAttributes(style, byStroke[cutStroke])
                 select (cut.Key, Style: style, Boundary: boundary, Curves: toSeq(cut).Strict()))
             let bySection = toHashMap(sections.Map(static cut => (cut.Key, (cut.Style, cut.Boundary))))
             let needsSolid = sections.Exists(static cut => Conversions.Present(cut.Style.HatchIndex).IsNone && cut.Style.BackgroundFillMode is SectionBackgroundFillMode.SolidColor)
             from solidPattern in needsSolid
                 ? use(static () => HatchPattern.Defaults.Solid).Bind(basic => HatchPatterns.FromDefaults(doc, basic.Name)).Bracket().Map(static index => Some(index))
                 : IO.pure(Option<int>.None)
             from lines in drawn.Choose(curve => curve.Section.Bind(bySection.Find).Match(
                     Some: static section => Conversions.Present(section.Style.BoundaryVisible, section.Boundary),
                     None: () => Some(byStroke[curve.Stroke])).Map(dress => (curve.Curve, Dress: dress)))
                 .Strict().MapM(item => Scopes.Retained(item.Curve, EditStage.Geometry<Curve>().Apply(item.Curve, [Step.Transformed<Curve>(placement)]))
                     .Map(curve => new GeometryPair(curve, Some(item.Dress))))
             from fills in sections.IsEmpty
                 ? IO.pure(Seq<Seq<GeometryPair>>())
                 : Tolerances.Read(doc).Bind(tolerances => sections.MapM(cut =>
                     Sectioned(cut.Style, solidPattern, cut.Curves, tolerances.Absolute, placement, attributes)))
             from marks in points.MapM(item => use(() => new Point(placement * item.At))
                 .Map(point => new GeometryPair(point, Some(byStroke[lineGroup.Stroke(item.Role)]))))
             from ids in ObjectEdits.Add(doc, lines + fills.Flatten() + marks)
             select ids).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private static IO<ObjectAttributes> Styled(RhinoDoc doc, StrokeStyle style, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           from linetype in (style.IsContinuous ? (LinetypeRef)BuiltInLinetype.Continuous : new ComponentRef<Linetype>(Linetypes.Name(style))).Resolve(doc)
           from styled in IO.lift(() => {
               (held.LinetypeSource, held.LinetypeIndex, held.PlotWeightSource, held.PlotWeight) =
                   (ObjectLinetypeSource.LinetypeFromObject, linetype, ObjectPlotWeightSource.PlotWeightFromObject, PlotWeight.Of(style.Width).ToHost());
           })
           select held;

    private static IO<ObjectAttributes> BoundaryAttributes(SectionStyle style, ObjectAttributes fallbackCut)
        => from held in use(fallbackCut.Duplicate)
           from applied in IO.lift(() => {
               if (!style.BoundaryColor.IsEmpty)
                   (held.ColorSource, held.ObjectColor) = (ObjectColorSource.ColorFromObject, style.BoundaryColor);
               if (!style.BoundaryPrintColor.IsEmpty)
                   (held.PlotColorSource, held.PlotColor) = (ObjectPlotColorSource.PlotColorFromObject, style.BoundaryPrintColor);
               ApplyPlotWeight(held, style.BoundaryPlotWeightMillimeters);
               using Linetype? custom = style.GetBoundaryLinetype();
               if (custom is not null) {
                   held.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                   held.SetCustomLinetype(custom);
               } else if (style.BoundaryLinetypeIndex != RhinoMath.UnsetIntIndex) {
                   held.RemoveCustomLinetype();
                   held.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                   held.LinetypeIndex = style.BoundaryLinetypeIndex;
               }
           })
           select held;

    // --- [SECTIONS]

    private static IO<Seq<GeometryPair>> Sectioned(
        SectionStyle style, Option<int> solidPattern, Seq<Curve> cuts, double tolerance, Transform placement, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           let background = style.BackgroundFillMode is SectionBackgroundFillMode.SolidColor
           let pattern = Conversions.Present(style.HatchIndex).Match(
               Some: index => {
                   ApplyHatchStyle(held, style);
                   if (background)
                       (held.HatchBackgroundFillColor, held.HatchBackgroundFillPrintColor) = (style.BackgroundFillColor, style.BackgroundFillPrintColor);
                   return Some(index);
               },
               None: () => !background ? None : solidPattern.Map(solid => {
                   (held.ColorSource, held.ObjectColor, held.PlotColorSource, held.PlotColor) = (
                       ObjectColorSource.ColorFromObject, style.BackgroundFillColor,
                       style.BackgroundFillPrintColor.IsEmpty ? ObjectPlotColorSource.PlotColorFromDisplay : ObjectPlotColorSource.PlotColorFromObject, style.BackgroundFillPrintColor);
                   return solid;
               }))
           from areas in pattern.Traverse(index => Hatched((index, held), style, cuts, tolerance, placement)).As()
           select areas.IfNone(Seq<GeometryPair>());

    private static IO<Seq<GeometryPair>> Hatched((int Pattern, ObjectAttributes Attributes) filled, SectionStyle style, Seq<Curve> cuts, double tolerance, Transform placement)
        => from loops in Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(cuts, tolerance)))
           let closed = loops.Filter(static loop => loop.IsClosed).Strict()
           from hatches in closed.IsEmpty ? IO.pure(Seq<Hatch>()) : Scopes.Acquired(Calls.Many(() => Hatch.Create(
               closed, filled.Pattern, style.HatchRotationRadians, style.HatchScale, tolerance), minimum: 0))
           from transformed in hatches.MapM(hatch => Calls.Accepted(() => hatch.Transform(placement))
               >> IO.lift(() => hatch.ScalePattern(placement))
               >> IO.pure(new GeometryPair(hatch, Some(filled.Attributes))))
           select transformed;

    private static void ApplyHatchStyle(ObjectAttributes held, SectionStyle style) {
        if (!style.HatchPatternColor.IsEmpty)
            (held.ColorSource, held.ObjectColor) = (ObjectColorSource.ColorFromObject, style.HatchPatternColor);
        if (!style.HatchPatternPrintColor.IsEmpty)
            (held.PlotColorSource, held.PlotColor) = (ObjectPlotColorSource.PlotColorFromObject, style.HatchPatternPrintColor);
        ApplyPlotWeight(held, style.HatchPatternPlotWeightMillimeters);
    }

    private static void ApplyPlotWeight(ObjectAttributes held, double hostWeight)
        => PlotWeight.FromSection(hostWeight).Iter(weight =>
            (held.PlotWeightSource, held.PlotWeight) = (ObjectPlotWeightSource.PlotWeightFromObject, weight.ToHost()));
}
