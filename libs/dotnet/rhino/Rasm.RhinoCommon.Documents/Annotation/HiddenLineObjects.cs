using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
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
        Seq<RhinoObject> subjects = default, Seq<ClippingPlaneObject> clippers = default)
        => (from styles in toSeq(LineRole.Items).MapM(role => Styled(doc, lineGroup, role, attributes).Map(style => (Role: role, Style: style))).Map(static held => toHashMap(held))
            from tolerances in Tolerances.Read(doc)
            from strokes in lines.Choose(line => line.Line.Role.Map(role => (line.Curve, Style: styles[role]))).MapM(stroke =>
                Placed(stroke.Curve, placement).Bind(curve => Added(doc, curve, stroke.Style)).Bracket())
            from hatches in toSeq(lines
                    .Choose(line =>
                        from subject in line.Line.Subject
                        from clip in line.Line.Clip
                        from source in subjects.At(subject)
                        where line.Line is { Visibility: HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Duplicate }
                            && line.Line.Kind.HasFlag(SilhouetteType.SectionCut)
                        select (Source: source, Clip: clip, line.Curve))
                    .GroupBy(static cut => (cut.Source, cut.Clip)))
                .MapM(cut => Sectioned(doc, tolerances, cut.Key.Source, clippers.At(cut.Key.Clip), toSeq(cut).Map(static held => held.Curve).Strict(), placement, attributes))
            select strokes + hatches.Flatten()).Bracket();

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

    private static IO<Curve> Placed(Curve source, Transform placement)
        => from copy in use(Products.Of(source.DuplicateCurve))
           from moved in Products.Accepted(() => copy.Transform(placement))
           select copy;

    private static IO<Guid> Added(RhinoDoc doc, GeometryBase geometry, ObjectAttributes attributes)
        => IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, attributes))));

    // --- [SECTIONS]

    private static IO<Seq<Guid>> Sectioned(
        RhinoDoc doc, Tolerances tolerances, RhinoObject source, Option<ClippingPlaneObject> clipper, Seq<Curve> cuts, Transform placement, ObjectAttributes attributes)
        => (from style in clipper.Traverse(held => use(Products.Of(() => source.Attributes.ComputedSectionStyle(doc, held.Attributes, computeColors: true, Guid.Empty)))).As()
            from fill in style.Traverse(held => Filled(doc, held, attributes).Map(filled => filled.Map(fill => (Style: held, fill.Pattern, fill.Attributes)))).As()
            from added in fill.Flatten().Traverse(filled =>
                from loops in Products.Acquired(Products.Many(() => Curve.JoinCurves(cuts, tolerances.Absolute)))
                from hatches in Products.Acquired(Products.Many(() => Hatch.Create(
                    loops.Filter(static loop => loop.IsClosed), filled.Pattern, filled.Style.HatchRotationRadians, filled.Style.HatchScale, tolerances.Absolute), required: false))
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
