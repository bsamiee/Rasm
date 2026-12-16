using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HiddenLine(
    HiddenLineDrawingSegment.Visibility Visibility, SilhouetteType Kind, Option<int> Subject, ComponentIndex Component, Option<int> Clip, bool SceneSilhouette,
    Seq<HiddenLineDrawingSegment.SideFill> Sides) {
    public Option<LineRole> Role
        => (Visibility, Kind) switch {
            (HiddenLineDrawingSegment.Visibility.Visible, var kind) when kind.HasFlag(SilhouetteType.SectionCut) => LineRole.Cut,
            (HiddenLineDrawingSegment.Visibility.Visible, var kind) when (kind & (SilhouetteType.Tangent | SilhouetteType.TangentProjects | SilhouetteType.NonSilhouetteTangent)) is not SilhouetteType.None
                => LineRole.Tangent,
            (HiddenLineDrawingSegment.Visibility.Visible, _) => LineRole.Outline,
            (HiddenLineDrawingSegment.Visibility.Hidden, _) => LineRole.Hidden,
            _ => None,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HiddenLineObjects {

    // --- [DRAWING]

    public static IO<Seq<Guid>> Draw(
        RhinoDoc doc, Seq<(Curve Curve, HiddenLine Line)> lines, LineGroup lineGroup, Transform placement, ObjectAttributes attributes,
        Seq<RhinoObject> subjects = default, Seq<ClippingPlaneObject> clippers = default, Option<Guid> viewport = default)
        => (from valid in IO.lift(Fault.Unless(placement.IsValid, RhinoReason.Invalid, placement))
            let strokes = lines.Choose(item => item.Line.Role.Map(role => (item.Curve, Role: role))).Strict()
            from styles in strokes.Map(static item => item.Role).Distinct().MapM(role => Styled(doc, lineGroup, role, attributes).Map(style => (role, style)))
            let byRole = toHashMap(styles)
            let cuts = toSeq(lines.Choose(item =>
                    from subject in item.Line.Subject
                    from clip in item.Line.Clip
                    where item.Line.Visibility is HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Duplicate
                        && item.Line.Kind.HasFlag(SilhouetteType.SectionCut)
                    from source in subjects.At(subject)
                    from clipper in clippers.At(clip)
                    select (Source: source, Clipper: clipper, item.Curve))
                .GroupBy(static cut => (cut.Source, cut.Clipper), static cut => cut.Curve)).Strict()
            from curves in strokes.MapM(item => use(EditStage.Geometry<Curve>().Apply(item.Curve, [Step.Transformed<Curve>(placement)]))
                .Map(curve => new GeometryPair(curve, Some(byRole[item.Role]))))
            from fills in cuts.IsEmpty ? IO.pure(Seq<Seq<GeometryPair>>()) : Tolerances.Read(doc).Bind(tolerances => cuts.MapM(cut =>
                Sectioned(doc, cut.Key.Source, cut.Key.Clipper, viewport.IfNone(attributes.ViewportId), toSeq(cut), tolerances.Absolute, placement, attributes)))
            from ids in ObjectEdits.Add(doc, curves + fills.Flatten())
            select ids).Bracket().OnMainThread;

    private static IO<ObjectAttributes> Styled(RhinoDoc doc, LineGroup lineGroup, LineRole role, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           let width = lineGroup.Width(role.Weight)
           from linetype in (role.Type == LineType.Continuous
               ? (LinetypeRef)new LinetypeRef.Continuous()
               : new LinetypeRef.Row(new ComponentRef<Linetype>.ByName(Linetypes.Name(role.Type, width)))).Resolve(doc)
           from styled in IO.lift(() => {
               (held.LinetypeSource, held.LinetypeIndex, held.PlotWeightSource, held.PlotWeight) =
                   (ObjectLinetypeSource.LinetypeFromObject, linetype, ObjectPlotWeightSource.PlotWeightFromObject, PlotWeight.Of(width).ToHost());
           })
           select held;

    // --- [SECTIONS]

    private static IO<Seq<GeometryPair>> Sectioned(RhinoDoc doc, RhinoObject source, ClippingPlaneObject clipper, Guid viewport,
        Seq<Curve> cuts, double tolerance, Transform placement, ObjectAttributes attributes)
        => from style in use(Products.Of(() => source.Attributes.ComputedSectionStyle(doc, clipper.Attributes, computeColors: true, viewport)))
           from fill in Filled(doc, style, attributes)
           from areas in fill.Traverse(filled => Hatched(filled, style, cuts, tolerance, placement)).As()
           select areas.IfNone(Seq<GeometryPair>());

    private static IO<Seq<GeometryPair>> Hatched((int Pattern, ObjectAttributes Attributes) filled, SectionStyle style, Seq<Curve> cuts, double tolerance, Transform placement)
        => from loops in Products.Acquired(Products.Many(() => Curve.JoinCurves(cuts, tolerance)))
           let closed = loops.Filter(static loop => loop.IsClosed).Strict()
           from hatches in closed.IsEmpty ? IO.pure(Seq<Hatch>()) : Products.Acquired(Products.Many(() => Hatch.Create(
               closed, filled.Pattern, style.HatchRotationRadians, style.HatchScale, tolerance), minimum: 0))
           from transformed in hatches.MapM(hatch => Products.Accepted(() => hatch.Transform(placement))
               >> IO.lift(() => hatch.ScalePattern(placement))
               >> IO.pure(new GeometryPair(hatch, Some(filled.Attributes))))
           select transformed;

    private static IO<Option<(int Pattern, ObjectAttributes Attributes)>> Filled(RhinoDoc doc, SectionStyle style, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           from pattern in (Conversions.Present(style.HatchIndex), style.BackgroundFillMode) switch {
               ( { IsSome: true } hatched, SectionBackgroundFillMode.SolidColor) => IO.lift(() => {
                   (held.HatchBackgroundFillColor, held.HatchBackgroundFillPrintColor) = (style.BackgroundFillColor, style.BackgroundFillPrintColor);
                   return hatched;
               }),
               ( { IsSome: true } hatched, _) => IO.pure(hatched),
               (_, SectionBackgroundFillMode.SolidColor) =>
                   from basic in use(static () => HatchPattern.Defaults.Solid)
                   from solid in HatchPatterns.FromDefaults(doc, basic.Name)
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
