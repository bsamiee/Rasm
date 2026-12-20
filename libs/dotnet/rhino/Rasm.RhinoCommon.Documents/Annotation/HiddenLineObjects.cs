using Rasm.Drafting.Linework;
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

public closed record ClipSource {
    public sealed record ByIndex(int Index) : ClipSource;

    public sealed record ByPlane(ClippingPlaneObject Clipper) : ClipSource;
}

public sealed record HiddenPoint(Point3d Location, HiddenLineDrawingPoint.Visibility Visibility, Option<int> Subject, ComponentIndex Component, Option<int> Clip) {
    public Option<LineRole> Role
        => Visibility switch {
            HiddenLineDrawingPoint.Visibility.Visible => LineRole.Outline,
            HiddenLineDrawingPoint.Visibility.Hidden => LineRole.Hidden,
            _ => None,
        };
}

public sealed record HiddenLine(
    HiddenLineDrawingSegment.Visibility Visibility, SilhouetteType Kind, Option<int> Subject, ComponentIndex Component, Option<int> Clip, bool SceneSilhouette,
    Seq<HiddenLineDrawingSegment.SideFill> Sides) {
    public Option<ClipSource> ClipSource { get; init; }

    public Option<LineRole> Role
        => (Visibility, Kind) switch {
            (HiddenLineDrawingSegment.Visibility.Visible, var kind) when kind.HasFlag(SilhouetteType.SectionCut) => LineRole.Cut,
            (HiddenLineDrawingSegment.Visibility.Visible, var kind)
                when (kind & (SilhouetteType.Tangent | SilhouetteType.TangentProjects | SilhouetteType.NonSilhouetteTangent)) is not SilhouetteType.None => LineRole.Tangent,
            (HiddenLineDrawingSegment.Visibility.Visible, _) => LineRole.Outline,
            (HiddenLineDrawingSegment.Visibility.Hidden, _) => LineRole.Hidden,
            _ => None,
        };
}

public sealed record HiddenLineDrawOptions(Seq<HiddenPoint> Points = default, Option<StrokeStyle> SceneSilhouetteStroke = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HiddenLineObjects {

    // --- [DRAWING]

    public static IO<Seq<Guid>> Draw(
        RhinoDoc doc, Seq<(Curve Curve, HiddenLine Line)> lines, LineGroup lineGroup, Transform placement, ObjectAttributes attributes,
        Seq<RhinoObject> subjects = default, Seq<ClippingPlaneObject> clippers = default, Option<Guid> viewport = default)
        => Draw(doc, lines, lineGroup, placement, attributes, new HiddenLineDrawOptions(), subjects, clippers, viewport);

    public static IO<Seq<Guid>> Draw(
        RhinoDoc doc, Seq<(Curve Curve, HiddenLine Line)> lines, LineGroup lineGroup, Transform placement, ObjectAttributes attributes, HiddenLineDrawOptions options,
        Seq<RhinoObject> subjects = default, Seq<ClippingPlaneObject> clippers = default, Option<Guid> viewport = default)
        => Commits.Commit(doc, nameof(Draw),
            (from valid in IO.lift(Fault.Unless(placement.IsValid, RhinoReason.Invalid, placement))
             let viewportId = viewport.IfNone(attributes.ViewportId)
             let visiblePoints = options.Points.Choose(point => point.Role.Map(role => (Point: point, Role: role))).Strict()
             let strokes = lines.Choose(item => item.Line.Role.Map(role => (item.Curve, item.Line, Role: role))).Strict()
             let cutEntries = lines.Choose(item =>
                 from subject in item.Line.Subject
                 where item.Line.Visibility is HiddenLineDrawingSegment.Visibility.Visible or HiddenLineDrawingSegment.Visibility.Duplicate
                     && item.Line.Kind.HasFlag(SilhouetteType.SectionCut)
                 from source in subjects.At(subject)
                 from clipper in ResolveClipper(item.Line, clippers)
                 select (Source: source, Clipper: clipper, item.Curve)).Strict()
             let cutGroups = toSeq(cutEntries.GroupBy(static cut => (cut.Source, cut.Clipper), static cut => cut.Curve)).Strict()
             let roles = (strokes.Map(static item => item.Role) + visiblePoints.Map(static item => item.Role) + (cutGroups.IsEmpty ? Seq<LineRole>() : Seq(LineRole.Cut))).Distinct().Strict()
             from styles in roles.MapM(role => Styled(doc, lineGroup.Stroke(role), attributes).Map(style => (role, style)))
             let byRole = toHashMap(styles)
             from silhouetteStyle in options.SceneSilhouetteStroke.Traverse(stroke => Styled(doc, stroke, attributes)).As()
             from sectionPairs in cutGroups.MapM(cut =>
                 use(Calls.Of(() => cut.Key.Source.Attributes.ComputedSectionStyle(doc, cut.Key.Clipper.Attributes, computeColors: true, viewportId)))
                     .Map(style => (cut.Key, Style: style, Curves: toSeq(cut).Strict())))
             let sectionStyles = toHashMap(sectionPairs.Map(static pair => (pair.Key, pair.Style)))
             from boundaryStyles in sectionPairs.MapM(pair => BoundaryAttributes(pair.Style, byRole[LineRole.Cut]).Map(dress => (pair.Key, Dress: dress)))
             let boundaryByCut = toHashMap(boundaryStyles)
             let needsSolid = sectionPairs.Exists(static pair => Conversions.Present(pair.Style.HatchIndex).IsNone && pair.Style.BackgroundFillMode is SectionBackgroundFillMode.SolidColor)
             from solidPattern in needsSolid
                 ? use(static () => HatchPattern.Defaults.Solid).Bind(basic => HatchPatterns.FromDefaults(doc, basic.Name)).Bracket().Map(static index => Some(index))
                 : IO.pure(Option<int>.None)
             from curves in strokes.Choose(item => {
                 Option<(RhinoObject Source, ClippingPlaneObject Clipper)> cutKey =
                     item.Role == LineRole.Cut
                         ? item.Line.Subject.Bind(index => subjects.At(index)).Bind(source => ResolveClipper(item.Line, clippers).Map(clipper => (source, clipper)))
                         : None;
                 Option<SectionStyle> section = cutKey.Bind(sectionStyles.Find);
                 return section.Exists(static style => !style.BoundaryVisible)
                     ? Option<(Curve Curve, ObjectAttributes Dress)>.None
                     : Some((item.Curve, Dress: cutKey.Bind(boundaryByCut.Find)
                         .IfNone(() => item.Line.SceneSilhouette ? silhouetteStyle.IfNone(() => byRole[item.Role]) : byRole[item.Role])));
             }).Strict().MapM(item => Scopes.Retained(item.Curve, EditStage.Geometry<Curve>().Apply(item.Curve, [Step.Transformed<Curve>(placement)]))
                 .Map(curve => new GeometryPair(curve, Some(item.Dress))))
             from fills in sectionPairs.IsEmpty
                 ? IO.pure(Seq<Seq<GeometryPair>>())
                 : Tolerances.Read(doc).Bind(tolerances => sectionPairs.MapM(pair =>
                     Sectioned(pair.Style, solidPattern, pair.Curves, tolerances.Absolute, placement, attributes)))
             from points in visiblePoints.MapM(item => use(() => new Point(placement * item.Point.Location))
                 .Map(point => new GeometryPair(point, Some(byRole[item.Role]))))
             from ids in ObjectEdits.Add(doc, curves + fills.Flatten() + points)
             select ids).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private static Option<ClippingPlaneObject> ResolveClipper(HiddenLine line, Seq<ClippingPlaneObject> clippers)
        => line.ClipSource.Match(
            Some: source => source switch {
                ClipSource.ByPlane plane => Some(plane.Clipper),
                ClipSource.ByIndex indexed => clippers.At(indexed.Index),
            },
            None: () => line.Clip.Bind(index => clippers.At(index)));

    private static IO<ObjectAttributes> Styled(RhinoDoc doc, StrokeStyle style, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           from linetype in (style.IsContinuous
               ? (LinetypeRef)new LinetypeRef.Continuous()
               : new LinetypeRef.Row(new ComponentRef<Linetype>.ByName(Linetypes.Name(style)))).Resolve(doc)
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
        => from fill in Filled(style, solidPattern, attributes)
           from areas in fill.Traverse(filled => Hatched(filled, style, cuts, tolerance, placement)).As()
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

    private static IO<Option<(int Pattern, ObjectAttributes Attributes)>> Filled(SectionStyle style, Option<int> solidPattern, ObjectAttributes attributes)
        => from held in use(attributes.Duplicate)
           from pattern in (Conversions.Present(style.HatchIndex), style.BackgroundFillMode) switch {
               ( { IsSome: true } hatched, SectionBackgroundFillMode.SolidColor) => IO.lift(() => {
                   ApplyHatchStyle(held, style);
                   (held.HatchBackgroundFillColor, held.HatchBackgroundFillPrintColor) = (style.BackgroundFillColor, style.BackgroundFillPrintColor);
                   return hatched;
               }),
               ( { IsSome: true } hatched, _) => IO.lift(() => {
                   ApplyHatchStyle(held, style);
                   return hatched;
               }),
               (_, SectionBackgroundFillMode.SolidColor) => IO.lift(() => solidPattern.Map(solid => {
                   (held.ColorSource, held.ObjectColor, held.PlotColorSource, held.PlotColor) = (
                       ObjectColorSource.ColorFromObject, style.BackgroundFillColor,
                       style.BackgroundFillPrintColor.IsEmpty ? ObjectPlotColorSource.PlotColorFromDisplay : ObjectPlotColorSource.PlotColorFromObject, style.BackgroundFillPrintColor);
                   return solid;
               })),
               _ => IO.pure(Option<int>.None),
           }
           select pattern.Map(index => (index, held));

    private static void ApplyHatchStyle(ObjectAttributes held, SectionStyle style) {
        if (!style.HatchPatternColor.IsEmpty)
            (held.ColorSource, held.ObjectColor) = (ObjectColorSource.ColorFromObject, style.HatchPatternColor);
        if (!style.HatchPatternPrintColor.IsEmpty)
            (held.PlotColorSource, held.PlotColor) = (ObjectPlotColorSource.PlotColorFromObject, style.HatchPatternPrintColor);
        ApplyPlotWeight(held, style.HatchPatternPlotWeightMillimeters);
    }

    private static void ApplyPlotWeight(ObjectAttributes held, double hostWeight)
        => ignore(SectionPlotWeight.FromHost(hostWeight) switch {
            SectionPlotWeight.FromObject => unit,
            SectionPlotWeight.NoPlot => SetPlotWeight(held, -1d),
            SectionPlotWeight.Default => SetPlotWeight(held, 0d),
            SectionPlotWeight.Millimeters mm => SetPlotWeight(held, mm.Value),
        });

    private static Unit SetPlotWeight(ObjectAttributes held, double millimeters) {
        (held.PlotWeightSource, held.PlotWeight) = (ObjectPlotWeightSource.PlotWeightFromObject, millimeters);
        return unit;
    }
}
