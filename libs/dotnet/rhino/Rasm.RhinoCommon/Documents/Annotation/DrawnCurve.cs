using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DrawnCurve(Curve Curve, Option<LineRole> Role) {
    public Option<StrokeStyle> Stroke { get; init; }
    public Option<(PlacedObject Source, ClippingPlaneObject Clipper)> Section { get; init; }

    public static IO<Seq<Guid>> Draw(
        RhinoDoc doc, Seq<DrawnCurve> curves, LineGroup lineGroup, Transform placement, ObjectAttributes attributes,
        Seq<(Point3d At, LineRole Role)> points = default, Option<Guid> viewport = default)
        => Commits.Write(doc,
            (from valid in IO.lift(Fault.Unless(placement.IsValid, RhinoReason.Invalid, placement))
             let cuts = toSeq(curves.Choose(static curve => curve.Section.Map(section => (Section: section, curve.Curve)))
                 .GroupBy(static cut => cut.Section, static cut => cut.Curve)).Strict()
             let view = viewport || Conversions.Present(attributes.ViewportId)
             from sections in cuts.MapM(cut =>
                 from worn in cut.Key.Source.Attributes(doc, view)
                 from style in use(Calls.Of(() => worn.ComputedSectionStyle(doc, cut.Key.Clipper.Attributes, computeColors: true, Conversions.Unset(view))))
                 select (cut.Key, Style: style, Curves: toSeq(cut).Strict()))
             let bySection = toHashMap(sections.Map(static cut => (cut.Key, cut.Style)))
             let drawn = curves.Choose(curve => curve.Role.Map(role => (curve.Curve, Pen: (
                     Stroke: curve.Stroke.IfNone(() => lineGroup.Stroke(role)), Section: curve.Section.Bind(bySection.Find)))))
                 .Filter(static curve => curve.Pen.Section.ForAll(static section => section.BoundaryVisible)).Strict()
             let marks = points.Map(point => (point.At, Pen: (Stroke: lineGroup.Stroke(point.Role), Section: Option<SectionStyle>.None))).Strict()
             let pens = (drawn.Map(static curve => curve.Pen) + marks.Map(static point => point.Pen)).Distinct()
             from styles in pens.MapM(pen =>
                 from held in use(attributes.Duplicate)
                 from worn in Linetypes.Worn(doc, pen.Stroke)
                 from styled in EditStage.InPlace<ObjectAttributes>().Apply(held, worn)
                 from edged in pen.Section.Traverse(section => Edged(doc, section, styled)).As()
                 select (pen, styled))
             let byPen = toHashMap(styles)
             let filled = sections.Filter(static cut => cut.Style.SectionFillRule is ObjectSectionFillRule.ClosedCurves || cut.Key.Source.Object.IsSolid)
             let needsSolid = filled.Exists(static cut => Conversions.Present(cut.Style.HatchIndex).IsNone && cut.Style.BackgroundFillMode is SectionBackgroundFillMode.SolidColor)
             from solidPattern in needsSolid
                 ? use(static () => HatchPattern.Defaults.Solid).Bind(basic => HatchPatterns.FromDefaults(doc, basic.Name)).Bracket().Map(static index => Some(index))
                 : IO.pure(Option<int>.None)
             from lines in drawn.MapM(item => Scopes.Retained(item.Curve, EditStage.Geometry<Curve>().Apply(item.Curve, [Step.Transformed<Curve>(placement)]))
                 .Map(curve => new GeometryPair(curve, Some(byPen[item.Pen]))))
             from fills in filled.IsEmpty
                 ? IO.pure(Seq<Seq<GeometryPair>>())
                 : Tolerances.Read(doc, view.Bind(id => Viewports.Read(doc, id, static row => Some(Viewports.SpaceIn(Some(row.Viewport)))))
                     .IfNone(() => attributes.Space is ActiveSpace.PageSpace ? Space.Page : Space.Model)).Bind(tolerances => filled.MapM(cut =>
                     Filled(cut.Style, solidPattern, cut.Curves, tolerances.Absolute, placement, attributes)))
             from dots in marks.MapM(item => use(() => new Point(placement * item.At)).Map(point => new GeometryPair(point, Some(byPen[item.Pen]))))
             from ids in ObjectEdits.Add(doc, lines + fills.Flatten() + dots)
             select ids).Bracket());

    private static IO<Unit> Edged(RhinoDoc doc, SectionStyle style, ObjectAttributes held)
        => from applied in IO.lift(() => Dress(held, style.BoundaryColor, style.BoundaryPrintColor, style.BoundaryPlotWeightMillimeters))
           from custom in Scopes.Acquired(IO.lift(() => Optional(style.GetBoundaryLinetype())))
           let line = custom.Map<LinetypeRef>(static pattern => pattern) || LinetypeRef.FromHost(style.BoundaryLinetypeIndex)
           from assigned in line.Traverse(pattern => pattern.Apply(doc, held)).As()
           let scale = style.BoundaryWidthScale
           from scaled in when(scale is > 0d and not 1d,
               from source in use(() => held.GetCustomLinetype() ?? doc.Linetypes.FindIndex(held.LinetypeIndex) ?? Linetype.Continuous)
               from copy in use(() => new Linetype(source) { Width = source.Width * scale })
               let taper = Conversions.Rows(source.GetTaperPoints())
               from tapered in unless(taper.IsEmpty, Linetypes.SetTaper(taper.Map(point => new Point2d(point.X, point.Y * scale))).Run(copy).Map(unit)).As()
               from attached in IO.lift(() => held.SetCustomLinetype(copy))
               select attached).As()
           select scaled;

    private static IO<Seq<GeometryPair>> Filled(
        SectionStyle style, Option<int> solidPattern, Seq<Curve> cuts, double tolerance, Transform placement, ObjectAttributes attributes) {
        return from held in use(attributes.Duplicate)
               let background = style.BackgroundFillMode is SectionBackgroundFillMode.SolidColor
               let pattern = Conversions.Present(style.HatchIndex).Match(
                   Some: index => {
                       Dress(held, style.HatchPatternColor, style.HatchPatternPrintColor, style.HatchPatternPlotWeightMillimeters);
                       _ = Conversions.Present(background, style).Iter(fill =>
                           (held.HatchBackgroundFillColor, held.HatchBackgroundFillPrintColor) = (fill.BackgroundFillColor, fill.BackgroundFillPrintColor));
                       return Some(index);
                   },
                   None: () => !background ? None : solidPattern.Map(solid => {
                       Dress(held, style.BackgroundFillColor, style.BackgroundFillPrintColor, RhinoMath.UnsetValue);
                       held.PlotColorSource = Conversions.Present(style.BackgroundFillPrintColor).IsNone
                           ? ObjectPlotColorSource.PlotColorFromDisplay : ObjectPlotColorSource.PlotColorFromObject;
                       return solid;
                   }))
               from areas in pattern.Traverse(index =>
                   from loops in Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(cuts, tolerance)))
                   let closed = loops.Filter(static loop => loop.IsClosed).Strict()
                   from hatches in closed.IsEmpty ? IO.pure(Seq<Hatch>()) : Scopes.Acquired(Calls.Many(() => Hatch.Create(
                       closed, index, style.HatchRotationRadians, style.HatchScale, tolerance), minimum: 0))
                   from transformed in hatches.MapM(hatch => Transformed(hatch, held))
                   select transformed).As()
               select areas.IfNone(Seq<GeometryPair>());

        IO<GeometryPair> Transformed(Hatch hatch, ObjectAttributes original)
            => Calls.Accepted(() => hatch.Transform(placement)) >> IO.lift(() => { hatch.ScalePattern(placement); }) >> IO.pure(new GeometryPair(hatch, Some(original)));
    }

    private static void Dress(ObjectAttributes held, System.Drawing.Color drawn, System.Drawing.Color printed, double millimeters) {
        _ = Conversions.Present(drawn).Iter(color => (held.ColorSource, held.ObjectColor) = (ObjectColorSource.ColorFromObject, color));
        _ = Conversions.Present(printed).Iter(color => (held.PlotColorSource, held.PlotColor) = (ObjectPlotColorSource.PlotColorFromObject, color));
        _ = PlotWeight.FromSection(millimeters).Iter(weight => (held.PlotWeightSource, held.PlotWeight) = (ObjectPlotWeightSource.PlotWeightFromObject, weight.ToHost()));
    }
}
