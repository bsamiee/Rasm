using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RichTextRunKind : uint {
    None = 0u,
    Text = 1u,
    Newline = 2u,
    SoftReturn = 3u,
    Paragraph = 4u,
    Column = 5u,
    Field = 6u,
    FieldValue = 7u,
    FontDef = 8u,
    Header = 9u,
    FontTable = 10u,
    ColorTable = 11u,
    Tab = 12u,
    ListBegin = 13u,
    ListEnd = 14u,
    ListItemBegin = 15u,
    ListItemEnd = 16u,
}

public enum StackedRunKind : uint {
    None = 0u,
    Stacked = 1u,
    Top = 2u,
    Bottom = 3u,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RichTextFont(
    string Family,
    string PostScriptName = "",
    uint ManagedFontSerial = 0u,
    Font.FontWeight Weight = Font.FontWeight.Normal,
    Font.FontStyle Style = Font.FontStyle.Upright,
    Font.FontStretch Stretch = Font.FontStretch.Medium,
    bool Underlined = false,
    bool Strikeout = false);

public sealed record StackedRunText(string Top, string Bottom, char Separator = '/');

public sealed record RichTextRun(
    RichTextRunKind Kind,
    string Text,
    string Display = "",
    Option<RichTextFont> Font = default,
    Option<Color> Color = default,
    double TextHeight = 0d,
    double LineSpaceScale = 0d,
    double HeightScaleFactor = 0d,
    double StackHeightFraction = 0d,
    StackedRunKind Stacked = StackedRunKind.None,
    Option<StackedRunText> StackedText = default,
    bool Superscript = false,
    bool Subscript = false,
    bool ApplyKerning = false,
    int ListDepth = 0,
    bool ListOrdered = false,
    int ListItemNumber = 0);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Func<DimensionStyle, T?> create, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : AnnotationBase
        => style.Map(address => DimensionStyles.Table.Find(doc, address)).IfNone(() => DimensionStyles.Table.Current(doc))
            .Bind(parent => Scopes.Transfer(Calls.Of(() => create(parent), member, line), made =>
                unless(overrides.IsEmpty, DimensionStyles.Override(doc, made, overrides)).As().Map(_ => made))).OnMainThread;

    public static IO<Guid> Add(
        RhinoDoc doc, AnnotationBase annotation, Option<Guid> viewport = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from held in use(() => attributes.Match(Some: static source => source.Duplicate(), None: doc.CreateDefaultAttributes))
            from target in IO.lift(() => viewport.Traverse(id => Optional(RhinoViewport.FromId(id))
                .Filter(view => view.ParentView is RhinoPageView parent && parent.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                .Map(static view => view.Id).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
            from layer in iff(attributes.IsNone && Native.Available, DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from row in layer.Traverse(id => Layers.Table.Find(doc, new ComponentRef<Layer>.ById(id))).As()
            from placed in IO.lift(() => {
                target.Match(
                    Some: id => (held.Space, held.ViewportId) = (ActiveSpace.PageSpace, id),
                    None: () => {
                        if (attributes.IsNone) (held.Space, held.ViewportId) = (ActiveSpace.ModelSpace, Guid.Empty);
                    });
                row.Iter(found => held.LayerIndex = found.Index);
            })
            from ids in ObjectEdits.Add(doc, [new GeometryPair(annotation, Some(held))], history, origin)
            from id in IO.lift(Conversions.Required(ids.Head))
            select id).Bracket().OnMainThread;

    public static IO<Guid> Measured<T>(
        RhinoDoc doc, DetailViewObject detail, Func<DimensionStyle, Transform, T?> create,
        Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default, Option<ObjectAttributes> attributes = default,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : Dimension
        => (from local in IO.lift(() => Fault.Unless(detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Missing, detail.Id))
            let ratio = detail.DetailGeometry.PageToModelRatio
            from parallel in IO.lift(Fault.Unless(ratio is > 0d and < double.PositiveInfinity, RhinoReason.Unsupported, detail.Id))
            let page = (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / ratio)
            from dimension in use(Create(doc, parent => create(parent, page.Xform), style, overrides, member, line))
            from measured in IO.lift(() => { (dimension.DetailMeasured, dimension.DistanceScale) = (detail.Id, page.Scale); })
            from id in Add(doc, dimension, Some(detail.Attributes.ViewportId), attributes)
            select id).Bracket().OnMainThread;

    public static IO<Guid> Measured(
        RhinoDoc doc, DetailViewObject detail, Line span, Point3d through, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default)
        => Measured(doc, detail, (parent, xform) => {
            (Point3d start, Point3d end, Point3d line) = (xform * span.From, xform * span.To, xform * through);
            return start.IsValid && end.IsValid && line.IsValid && start != end
                ? LinearDimension.Create(AnnotationType.Rotated, parent, Plane.WorldXY, Vector3d.XAxis, start, end, line, Math.Atan2(end.Y - start.Y, end.X - start.X))
                : null;
        }, style, overrides);

    // --- [EDITS]

    public static IO<Unit> SaveOverrides(RhinoDoc doc, ObjectTarget annotations)
        => Commits.Commit(doc, nameof(SaveOverrides),
            ObjectEdits.Edit<AnnotationBase>(doc, annotations, _ => [Step.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy))]).Map(static _ => unit),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static Step<AnnotationBase> WrapText(Option<double> width = default)
        => Step.Write<AnnotationBase>(annotation => WrapText(annotation, width));

    public static IO<Unit> WrapText(AnnotationBase annotation, Option<double> width = default)
        => width.Match(
            Some: value => IO.lift(() => Fault.Unless(value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, value).Map(valid => {
                annotation.WrapText(valid);
                return unit;
            })),
            None: () => IO.lift(annotation.WrapText)).OnMainThread;

    // --- [LAYERS]

    public static unsafe IO<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => IO.lift(() => Native.Value<Guid>(doc.RuntimeSerialNumber, layer => DocumentNative.rhino_dimension_layer_read(doc.RuntimeSerialNumber, layer)))
            .Map(Conversions.Present).OnMainThread;

    public static IO<Unit> DimensionLayer(RhinoDoc doc, Option<Guid> layer)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rhino_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))))
            .Map(static _ => unit).OnMainThread;

    // --- [TEXT]

    public static IO<string> Text(RhinoDoc doc, DimensionObject owner)
        => IO.lift(() => Conversions.Required(owner.AnnotationGeometry, subject: owner.Id))
            .Bind(geometry => DisplayText(doc, geometry, owner.Attributes.Space))
            .OnMainThread;

    public static IO<string> Text(RhinoDoc doc, AnnotationObjectBase owner)
        => IO.lift(() => Conversions.Required(owner.AnnotationGeometry, subject: owner.Id))
            .Bind(geometry => DisplayText(doc, geometry, owner.Attributes.Space))
            .OnMainThread;

    public static IO<string> DisplayText(RhinoDoc doc, AnnotationBase geometry, ActiveSpace space = ActiveSpace.ModelSpace)
        => (from style in DimensionStyles.Effective(doc, geometry, None)
            let units = geometry is Dimension { DetailMeasured: var detail } && detail != Guid.Empty
                ? doc.ModelUnits
                : space is ActiveSpace.PageSpace ? doc.PageUnits : doc.ModelUnits
            from text in IO.lift(Fin<string> () => geometry switch {
                LinearDimension linear => linear.GetDistanceDisplayText(units, style),
                AngularDimension angular => angular.GetAngleDisplayText(style),
                RadialDimension radial => radial.GetDistanceDisplayText(units, style),
                OrdinateDimension ordinate => ordinate.GetDistanceDisplayText(units, style),
                Centermark mark => Conversions.Unset(Optional(mark.PlainText)),
                TextEntity note => Conversions.Unset(Optional(note.PlainText)),
                Leader leader => Conversions.Unset(Optional(leader.PlainText)),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            select text).Bracket().OnMainThread;

    public static IO<Transform> TextTransform(AnnotationBase annotation, DimensionStyle style, double scale, Option<RhinoViewport> viewport)
        => (from info in viewport.Traverse(static view => use(() => new ViewportInfo(view))).As()
            from xform in IO.lift(Fin<Transform> () => annotation switch {
                Dimension dimension => Conversions.Required(info).Map(view => dimension.GetTextTransform(view, style, scale, style.DrawForward)),
                TextEntity text => info.Match(Some: view => text.GetTextTransform(view, scale, style), None: () => text.GetTextTransform(scale, style)),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            from valid in IO.lift(Fault.Unless(xform.IsValid && !xform.IsZero, RhinoReason.Declined, annotation.AnnotationType))
            select xform).Bracket().OnMainThread;

    // --- [OUTLINES]

    public static IO<Seq<Seq<T>>> Outlines<T>(RhinoDoc doc, TextEntity text, Option<Transform> placement, Func<TextEntity, DimensionStyle, IO<Seq<Seq<T>>>> create) where T : GeometryBase
        => (from copy in use(Calls.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Calls.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from created in create(copy, style)
            select created).Bracket().OnMainThread;

    public static IO<Seq<Seq<Curve>>> Curves(
        RhinoDoc doc, TextEntity text, bool allowOpen = false, bool makeSmallCaps = false, double smallCapsScale = 1d, double spacing = 0d, Option<Transform> placement = default)
        => Outlines(doc, text, placement, (copy, style) => Grouped(() => copy.CreateCurvesGrouped(style, allowOpen, makeSmallCaps, smallCapsScale, spacing)));

    public static IO<Seq<Seq<Brep>>> Surfaces(
        RhinoDoc doc, TextEntity text, bool makeSmallCaps = false, double smallCapsScale = 1d, double spacing = 0d, Option<Transform> placement = default)
        => Outlines(doc, text, placement, (copy, style) => Grouped(() => copy.CreateSurfacesGrouped(style, makeSmallCaps, smallCapsScale, spacing)));

    public static IO<Seq<Seq<Brep>>> Polysurfaces(
        RhinoDoc doc, TextEntity text, double height, bool makeSmallCaps = false, double smallCapsScale = 1d, double spacing = 0d, Option<Transform> placement = default)
        => Outlines(doc, text, placement, (copy, style) => Grouped(() => copy.CreatePolysurfacesGrouped(style, makeSmallCaps, smallCapsScale, height, spacing)));

    public static IO<Seq<Seq<Extrusion>>> Extrusions(
        RhinoDoc doc, TextEntity text, double height, bool makeSmallCaps = false, double smallCapsScale = 1d, double spacing = 0d, Option<Transform> placement = default)
        => Outlines(doc, text, placement, (copy, style) => Grouped(() => copy.CreateExtrusionsGrouped(style, makeSmallCaps, smallCapsScale, height, spacing)));

    private static IO<Seq<Seq<T>>> Grouped<T>(Func<System.Collections.Generic.List<T[]>?> create) where T : GeometryBase
        => Scopes.Acquired(
            IO.lift(() => Conversions.Required(create()).Map(static groups => toSeq(groups).Map(static group => Conversions.Rows(group)).Strict())),
            static groups => IO.lift(() => Calls.Disposed(groups.Flatten())));

    // --- [RICH_TEXT_RUNS]

    public static unsafe IO<Seq<RichTextRun>> RichTextRuns(AnnotationBase annotation)
        => Native.Available
            ? IO.lift(() => Native.Rows<rhino_text_run, RichTextRun>(
                annotation.AnnotationType,
                static row => new RichTextRun(
                    (RichTextRunKind)row.run_type,
                    Native.Text(row.text),
                    Native.Text(row.display),
                    row.has_font
                        ? Some(new RichTextFont(
                            Native.Text(row.font_family),
                            Native.Text(row.postscript_name),
                            row.managed_font_serial,
                            (Font.FontWeight)row.font_weight,
                            (Font.FontStyle)row.font_style,
                            (Font.FontStretch)row.font_stretch,
                            row.underlined,
                            row.strikeout))
                        : None,
                    row.has_color ? Some(Native.Argb(row.color)) : None,
                    row.text_height,
                    row.line_space_scale,
                    row.height_scale_factor,
                    row.stack_height_fraction,
                    (StackedRunKind)row.stacked,
                    (StackedRunKind)row.stacked is StackedRunKind.Stacked
                        ? Some(new StackedRunText(
                            Native.Text(row.stacked_top),
                            Native.Text(row.stacked_bottom),
                            row.stacked_separator is > 0u and <= char.MaxValue ? (char)row.stacked_separator : '/'))
                        : None,
                    row.superscript,
                    row.subscript,
                    row.apply_kerning,
                    row.list_depth,
                    row.list_ordered,
                    row.list_item_number),
                rows => DocumentNative.rhino_annotation_runs_read((void*)Interop.NativeGeometryConstPointer(annotation), *rows),
                annotation)).OnMainThread
            : IO.fail<Seq<RichTextRun>>(Native.Unavailable);

    public static unsafe IO<Unit> WriteRichTextRuns(AnnotationBase annotation, Seq<RichTextRun> runs)
        => Native.Available
            ? IO.lift(() => WriteRuns(annotation, runs.Strict())).OnMainThread
            : IO.fail<Unit>(Native.Unavailable);

    private static unsafe Fin<Unit> WriteRuns(AnnotationBase annotation, Seq<RichTextRun> runs) {
        if (runs.IsEmpty)
            return Native.Value<byte>(
                annotation.AnnotationType,
                _ => DocumentNative.rhino_annotation_runs_write((void*)Interop.NativeGeometryNonConstPointer(annotation), runs: null, 0u),
                annotation).Map(unit);

        string[] strings = [.. runs.Bind(static run => Seq(
            run.Text,
            Conversions.Unset(run.Font.Map(static font => font.Family)),
            Conversions.Unset(run.Font.Map(static font => font.PostScriptName)),
            Conversions.Unset(run.StackedText.Map(static stack => stack.Top)),
            Conversions.Unset(run.StackedText.Map(static stack => stack.Bottom))))];
        System.Runtime.InteropServices.GCHandle[] pins = new System.Runtime.InteropServices.GCHandle[strings.Length];
        try {
            rhino_text Pin(int slot) {
                string held = strings[slot];
                pins[slot] = System.Runtime.InteropServices.GCHandle.Alloc(held, System.Runtime.InteropServices.GCHandleType.Pinned);
                return new() { units = (ushort*)pins[slot].AddrOfPinnedObject(), count = (nuint)held.Length };
            }

            rhino_text_run[] lowered = [.. runs.Map((run, index) => new rhino_text_run {
                text = Pin(index * 5),
                font_family = Pin(index * 5 + 1),
                postscript_name = Pin(index * 5 + 2),
                stacked_top = Pin(index * 5 + 3),
                stacked_bottom = Pin(index * 5 + 4),
                text_height = run.TextHeight,
                line_space_scale = run.LineSpaceScale,
                height_scale_factor = run.HeightScaleFactor,
                stack_height_fraction = run.StackHeightFraction,
                color = run.Color.Match(Some: Native.Argb, None: static () => default),
                run_type = (uint)run.Kind,
                stacked = (uint)run.Stacked,
                managed_font_serial = run.Font.Map(static font => font.ManagedFontSerial).IfNone(0u),
                font_weight = run.Font.Map(static font => (uint)font.Weight).IfNone(0u),
                font_style = run.Font.Map(static font => (uint)font.Style).IfNone(0u),
                font_stretch = run.Font.Map(static font => (uint)font.Stretch).IfNone(0u),
                stacked_separator = run.StackedText.Map(static stack => (uint)stack.Separator).IfNone(0u),
                list_depth = run.ListDepth,
                list_item_number = run.ListItemNumber,
                underlined = run.Font.Exists(static font => font.Underlined),
                strikeout = run.Font.Exists(static font => font.Strikeout),
                superscript = run.Superscript,
                subscript = run.Subscript,
                apply_kerning = run.ApplyKerning,
                list_ordered = run.ListOrdered,
                has_color = run.Color.IsSome,
                has_font = run.Font.IsSome,
            })];
            return Native.Pinned<rhino_text_run, Fin<byte>>(lowered, pinned => Native.Value<byte>(
                runs.Count,
                _ => DocumentNative.rhino_annotation_runs_write((void*)Interop.NativeGeometryNonConstPointer(annotation), pinned, (nuint)lowered.Length),
                annotation)).Map(unit);
        } finally {
            foreach (System.Runtime.InteropServices.GCHandle pin in pins)
                if (pin.IsAllocated) pin.Free();
        }
    }

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(Enumerable.Range(0, map.Length / 3)).Map(index => (Run: map[3 * index], Start: map[3 * index + 1], Length: map[3 * index + 2])).Strict());
            }
        }
    }

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(Dimension dimension, DimensionStyle style, double scale)
        => Display((AnnotationBase)dimension, style, scale);

    public static unsafe IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(AnnotationBase annotation, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => {
            static (Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text) Drawing(
                System.Collections.Generic.IEnumerable<Line> lines, Point3d[] corners, System.Collections.Generic.IEnumerable<Arc> arcs)
                => (toSeq(lines).Filter(static line => line.IsValid).Strict(), toSeq(arcs).Filter(static arc => arc.IsValid).Strict(), toSeq(corners));

            return Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Bind(_ => annotation switch {
                LinearDimension linear when linear.GetTextRectangle(out Point3d[] text) && linear.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines)
                    => Drawing(lines, text, []),
                RadialDimension radial when radial.GetTextRectangle(out Point3d[] text) && radial.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines)
                    => Drawing(lines, text, []),
                OrdinateDimension ordinate when ordinate.GetTextRectangle(out Point3d[] text) && ordinate.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines)
                    => Drawing(lines, text, []),
                Centermark mark when mark.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines) => Drawing(lines, [], []),
                AngularDimension angular => AngularDisplay(angular, style, scale),
                Leader leader => LeaderDisplay(leader, style, scale),
                TextEntity note => TextDisplay(note),
                LinearDimension or RadialDimension or OrdinateDimension or Centermark => Fault.Of(RhinoReason.Declined, annotation.AnnotationType),
                _ => Fault.Of(RhinoReason.Unsupported, annotation.AnnotationType),
            });
        }).OnMainThread;

    private static unsafe Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> AngularDisplay(AngularDimension angular, DimensionStyle style, double scale) {
        Point3d[] text = angular.GetTextRectangle(out Point3d[] corners) ? corners : [];
        return Native.Available
            ? Native.Value<rhino_angular_display>(angular.AnnotationType, display =>
                    DocumentNative.rhino_dim_angular_display_lines_read((void*)Interop.NativeGeometryConstPointer(angular), (void*)Attributes.ConstPointer(style), scale, display), angular, style)
                .Map(display => (
                    Lines: Seq(display.has_line[0] ? Some(display.lines[0]) : None, display.has_line[1] ? Some(display.lines[1]) : None).Somes().Filter(static line => line.IsValid).Strict(),
                    Arcs: Seq(display.has_arc[0] ? Some(display.arcs[0]) : None, display.has_arc[1] ? Some(display.arcs[1]) : None).Somes().Filter(static arc => arc.IsValid).Strict(),
                    Text: toSeq(text)))
            : angular.Get3dPoints(out _, out Point3d first, out Point3d second, out Point3d start, out Point3d end, out Point3d through, out _)
                ? (toSeq<Line>([new Line(first, start), new Line(second, end)]).Filter(static line => line.IsValid).Strict(),
                    toSeq<Arc>([new Arc(start, through, end)]).Filter(static arc => arc.IsValid).Strict(), toSeq(text))
                : Fault.Of(RhinoReason.Declined, angular.AnnotationType);
    }

    private static unsafe Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> LeaderDisplay(Leader leader, DimensionStyle style, double scale) {
        Point3d[] points = leader.Points3D ?? [];
        Seq<Line> lines = points.Length < 2
            ? []
            : toSeq(Range(0, points.Length - 1)).Map(index => new Line(points[index], points[index + 1])).Filter(static line => line.IsValid).Strict();
        Seq<Point3d> text = TextCorners(leader).IfNone(() => {
            Point2d attach = leader.GetTextPoint2d(style, scale);
            return attach.IsValid && leader.Plane.IsValid ? Seq(leader.Plane.PointAt(attach.X, attach.Y)) : [];
        });
        return (lines, Seq<Arc>(), text);
    }

    private static unsafe Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> TextDisplay(TextEntity note)
        => TextCorners(note)
            .Map(static corners => (Seq<Line>(), Seq<Arc>(), corners))
            .ToFin(Fault.Of(RhinoReason.Declined, note.AnnotationType))
            .BindFail(_ => note.Plane.IsValid && note.GetBoundingBox(note.Plane, out Box box).IsValid
                ? (Seq<Line>(), Seq<Arc>(), Seq(box.PointAt(0d, 0d, 0d), box.PointAt(1d, 0d, 0d), box.PointAt(1d, 1d, 0d), box.PointAt(0d, 1d, 0d)))
                : Fault.Of(RhinoReason.Declined, note.AnnotationType));

    private static unsafe Option<Seq<Point3d>> TextCorners(AnnotationBase annotation)
        => Native.Available
            ? Native.Value<rhino_text_corners>(
                    annotation.AnnotationType,
                    corners => DocumentNative.rhino_annotation_text_corners_read((void*)Interop.NativeGeometryConstPointer(annotation), corners),
                    annotation)
                .ToOption()
                .Map(static held => Seq(held.corners[0], held.corners[1], held.corners[2], held.corners[3]).Filter(static point => point.IsValid).Strict())
                .Filter(static points => points.Count is 4)
            : None;
}
