using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RichTextRunKind {
    None = 0,
    Text = 1,
    Newline = 2,
    SoftReturn = 3,
    Paragraph = 4,
    Column = 5,
    Field = 6,
    FieldValue = 7,
    FontDef = 8,
    Header = 9,
    FontTable = 10,
    ColorTable = 11,
    Tab = 12,
    ListBegin = 13,
    ListEnd = 14,
    ListItemBegin = 15,
    ListItemEnd = 16,
}

[Description("Text above and below a fraction. An empty bottom raises the run and an empty top lowers it")]
public sealed record StackedText(string Top, string Bottom, Option<Rune> Separator = default);

public sealed record RichTextRun(
    RichTextRunKind Kind,
    string Text,
    string Display = "",
    Option<Font> Font = default,
    Option<System.Drawing.Color> Color = default,
    double TextHeight = 0d,
    double LineSpaceScale = 0d,
    double HeightScaleFactor = 0d,
    double StackHeightFraction = 0d,
    Option<StackedText> Stack = default,
    bool ApplyKerning = false,
    int ListDepth = 0,
    bool ListOrdered = false,
    int ListItemNumber = 0);

public sealed record FontMetrics(
    double Ascent,
    double Descent,
    double AscentOfCapital,
    double LineSpace,
    double GlyphScale,
    int UnitsPerEm,
    uint ManagedFontSerial,
    bool IsSubstituted,
    Option<string> SubstituteName);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {
    private enum StackRole { None, Stacked, Top, Bottom }

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Func<DimensionStyle, T?> create, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default,
        [CallerArgumentExpression(nameof(create))] string expression = "") where T : AnnotationBase
        => style.Map(address => DimensionStyles.Table.Find(doc, address)).IfNone(() => DimensionStyles.Table.Current(doc))
            .Bind(parent => Scopes.Transfer(Calls.Of(() => create(parent), expression), made =>
                unless(overrides.IsEmpty, DimensionStyles.Override(doc, made, overrides)).As().Map(_ => made))).OnMainThread;

    public static IO<Guid> Add(
        RhinoDoc doc, AnnotationBase annotation, Option<Guid> viewport = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, bool reference = false)
        => (from held in use(() => attributes.Match(Some: static source => source.Duplicate(), None: doc.CreateDefaultAttributes))
            from target in IO.lift(() => viewport.Traverse(id => Optional(RhinoViewport.FromId(id))
                .Filter(view => view.ParentView is RhinoPageView parent && parent.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                .Map(static view => view.Id).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
            from layer in iff(attributes.IsNone && Native.Available, DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from row in layer.Traverse(id => Layers.Table.Find(doc, id)).As()
            from placed in IO.lift(() => {
                target.Match(
                    Some: id => (held.Space, held.ViewportId) = (ActiveSpace.PageSpace, id),
                    None: () => {
                        if (attributes.IsNone) (held.Space, held.ViewportId) = (ActiveSpace.ModelSpace, Guid.Empty);
                    });
                row.Iter(found => held.LayerIndex = found.Index);
            })
            from ids in ObjectEdits.Add(doc, [new GeometryPair(annotation, Some(held))], history, reference)
            from id in IO.lift(Conversions.Required(ids.Head))
            select id).Bracket().OnMainThread;

    public static IO<Guid> Measured<T>(
        RhinoDoc doc, DetailViewObject detail, Func<DimensionStyle, Transform, T?> create,
        Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default, Option<ObjectAttributes> attributes = default,
        [CallerArgumentExpression(nameof(create))] string expression = "") where T : Dimension
        => (from local in IO.lift(() => Fault.Unless(detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Missing, detail.Id))
            let ratio = detail.DetailGeometry.PageToModelRatio
            from parallel in IO.lift(Fault.Unless(ratio is > 0d and < double.PositiveInfinity, RhinoReason.Unsupported, detail.Id))
            let page = (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / ratio)
            from dimension in use(Create(doc, parent => create(parent, page.Xform), style, overrides, expression))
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
        => Commits.Write(doc,
            ObjectEdits.Edit<AnnotationBase>(doc, annotations, _ => [Step.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy))]).Map(static _ => unit)).Map(static _ => unit).OnMainThread;

    public static Step<AnnotationBase> WrapText(Option<double> width = default)
        => Step.Write<AnnotationBase>(annotation => width.Match(
            Some: value => IO.lift(() => Fault.Unless(value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, value).Map(_ => {
                annotation.WrapText(value);
                return unit;
            })),
            None: () => IO.lift(() => annotation.WrapText())));

    // --- [LAYERS]

    public static unsafe IO<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => IO.lift(() => Native.Value<Guid>(doc.RuntimeSerialNumber, layer => DocumentNative.rhino_dimension_layer_read(doc.RuntimeSerialNumber, layer)))
            .Map(Conversions.Present).OnMainThread;

    public static IO<Unit> DimensionLayer(RhinoDoc doc, Option<Guid> layer)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rhino_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))))
            .Map(static _ => unit).OnMainThread;

    // --- [TEXT]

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

    public static IO<Seq<Seq<T>>> Outlines<T>(
        RhinoDoc doc, TextEntity text, Func<TextEntity, DimensionStyle, System.Collections.Generic.List<T[]>?> create, Option<Transform> placement = default,
        [CallerArgumentExpression(nameof(create))] string expression = "") where T : GeometryBase
        => (from copy in use(Calls.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Calls.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from groups in IO.lift(() => Conversions.Required(create(copy, style), expression: expression))
            select toSeq(groups).Map(static glyph => Conversions.Rows(glyph)).Strict()).Bracket().OnMainThread;

    // --- [RICH_TEXT_RUNS]

    public static unsafe IO<Seq<RichTextRun>> RichTextRuns(AnnotationBase annotation)
        => IO.lift(() => Native.Rows<rhino_text_run, RichTextRun>(
            annotation.AnnotationType,
            static row => new RichTextRun(
                (RichTextRunKind)row.run_type,
                Native.Text(row.text),
                Native.Text(row.display),
                row.typeface.font is not null
                    ? Some(new Font(Native.Text(row.typeface.family), (Font.FontWeight)row.typeface.weight, (Font.FontStyle)row.typeface.style,
                        (Font.FontStretch)row.typeface.stretch, row.typeface.underlined, row.typeface.strikeout))
                    : None,
                row.has_color ? Some(Native.Argb(row.color)) : None,
                row.text_height,
                row.line_space_scale,
                row.height_scale_factor,
                row.stack_height_fraction,
                (row.superscript ? StackRole.Top : row.subscript ? StackRole.Bottom : (StackRole)row.stacked) switch {
                    StackRole.Stacked => Some(new StackedText(
                        Native.Text(row.stacked_top), Native.Text(row.stacked_bottom), row.stacked_separator is 0u ? None : Some(new Rune(row.stacked_separator)))),
                    StackRole.Top => Some(new StackedText(Native.Text(row.text), "")),
                    StackRole.Bottom => Some(new StackedText("", Native.Text(row.text))),
                    StackRole.None => None,
                },
                row.apply_kerning,
                row.list_depth,
                row.list_ordered,
                row.list_item_number),
            rows => DocumentNative.rhino_annotation_runs_read((ON_Geometry*)Interop.NativeGeometryConstPointer(annotation), *rows),
            annotation)).OnMainThread;

    public static unsafe IO<Unit> WriteRichTextRuns(AnnotationBase annotation, Seq<RichTextRun> runs)
        => IO.lift(() => {
            Seq<string> texts = runs.Bind(static run => (run.Kind is RichTextRunKind.Field ? Seq(run.Text, run.Display) : Seq(run.Text))
                + run.Font.ToSeq().Bind(static font => Seq(font.FamilyName, font.PostScriptName))
                + run.Stack.ToSeq().Bind(static stack => Seq(stack.Top, stack.Bottom))).Distinct().Strict();
            FrozenDictionary<string, int> starts = texts.Zip(texts.Scan(0, static (at, text) => checked(at + text.Length)), static (text, at) => (text, at))
                .ToFrozenDictionary(static row => row.text, static row => row.at, StringComparer.Ordinal);
            return Native.Sent(string.Concat(texts), joined => {
                return Native.Refusing(refused => Native.Pinned(runs.Map(Lowered), pinned => Native.Value<byte>(
                    annotation.AnnotationType,
                    _ => DocumentNative.rhino_annotation_runs_write((ON_Geometry*)Interop.NativeGeometryNonConstPointer(annotation), pinned, (nuint)runs.Count, refused),
                    annotation))).Map(static _ => unit);

                rhino_text Held(string text) => new() { units = joined.units + starts[text], count = (nuint)text.Length };

                rhino_text_run Lowered(RichTextRun run) {
                    rhino_text_run row = new() {
                        text = Held(run.Text),
                        display = run.Kind is RichTextRunKind.Field ? Held(run.Display) : default,
                        typeface = run.Font.Map(font => new rhino_typeface {
                            family = Held(font.FamilyName),
                            postscript_name = Held(font.PostScriptName),
                            weight = (uint)font.Weight,
                            style = (uint)font.Style,
                            stretch = (uint)font.Stretch,
                            underlined = font.Underlined,
                            strikeout = font.Strikeout,
                        }).IfNone(default(rhino_typeface)),
                        has_color = run.Color.IsSome,
                        color = Native.Argb(Conversions.Unset(run.Color)),
                        text_height = run.TextHeight,
                        line_space_scale = run.LineSpaceScale,
                        height_scale_factor = run.HeightScaleFactor,
                        stack_height_fraction = run.StackHeightFraction,
                        run_type = (uint)run.Kind,
                        list_depth = run.ListDepth,
                        list_item_number = run.ListItemNumber,
                        apply_kerning = run.ApplyKerning,
                        list_ordered = run.ListOrdered,
                    };
                    return run.Stack.Match(None: () => row, Some: stack => stack switch {
                        { Bottom: "" } => row with { stacked = (uint)StackRole.Top, superscript = true },
                        { Top: "" } => row with { stacked = (uint)StackRole.Bottom, subscript = true },
                        _ => row with {
                            stacked = (uint)StackRole.Stacked,
                            stacked_top = Held(stack.Top),
                            stacked_bottom = Held(stack.Bottom),
                            stacked_separator = stack.Separator.Map(static rune => (uint)rune.Value).IfNone(0u),
                        },
                    });
                }
            });
        }).OnMainThread;

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(Enumerable.Range(0, map.Length / 3)).Map(index => (Run: map[3 * index], Start: map[3 * index + 1], Length: map[3 * index + 2])).Strict());
            }
        }
    }

    // --- [FONTS]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(Font font);

    public static unsafe IO<FontMetrics> Metrics(Font font)
        => IO.lift(() => Native.Rows<rhino_font_metrics, FontMetrics>(
                font.FamilyName,
                static row => new FontMetrics(
                    row.ascent, row.descent, row.ascent_of_capital, row.line_space, row.glyph_scale, row.units_per_em, row.managed_font_serial, row.is_substituted,
                    row.is_substituted ? Conversions.Present(Native.Text(row.substitute_name)) : None),
                rows => {
                    rhino_typeface typeface = new() { font = (ON_Font*)ConstPointer(font) };
                    return DocumentNative.rhino_font_metrics_read(&typeface, *rows);
                },
                font)
            .Bind(rows => Conversions.Required(rows.Head, subject: font.FamilyName))).OnMainThread;

    public static unsafe IO<(Option<uint> RhinoCount, Seq<string> CandidateNames)> MissingFonts(RhinoDoc doc)
        => iff(IO.lift(static () => Native.Available),
            IO.lift(() => Native.Rows<uint, rhino_text, string>(doc.RuntimeSerialNumber, Native.Text,
                (missing, rows) => DocumentNative.rhino_missing_fonts_read(doc.RuntimeSerialNumber, missing, rows))
                .Map(static read => (RhinoCount: Some(read.Value), CandidateNames: Candidates(read.Rows)))),
            from objects in ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.TextDot).In(doc)
            let geometry = objects.Choose(static item => Optional(item.Geometry)).Strict()
            let styles = DimensionStyles.Table.Live(doc).Map(static style => style.Font)
            let fonts = styles + toSeq(geometry.OfType<AnnotationBase>()).Bind(static annotation => Seq(annotation.Font, annotation.FirstCharFont))
            let missing = fonts.Filter(static font => font is { IsInstalled: false })
                .Map(static font => Conversions.Present(font.PostScriptName).IfNone(() => font.FamilyName))
            let dots = Candidates(toSeq(geometry.OfType<TextDot>()).Map(static dot => dot.FontFace))
            let installed = dots.IsEmpty ? Seq<Font>() : Conversions.Rows(Font.InstalledFonts())
            let names = installed.Bind(static font => Seq(font.FamilyName, font.EnglishFamilyName, font.LogfontName, font.PostScriptName,
                font.FamilyPlusFaceName, font.QuartetName, font.EnglishQuartetName, font.RichTextFontName)).ToHashSet(StringComparer.OrdinalIgnoreCase)
            let unknown = dots.Filter(candidate => !names.Contains(candidate))
            select (RhinoCount: Option<uint>.None, CandidateNames: Candidates(missing + unknown))).As().OnMainThread;

    private static Seq<string> Candidates(Seq<string> names) => toSeq(names.Filter(static name => !string.IsNullOrWhiteSpace(name)).Distinct(StringComparer.OrdinalIgnoreCase)).Strict();

    public static unsafe IO<(Mesh Geometry, double BoundaryArea, double TriangleArea, uint Errors, uint Warnings)> TextMesh(
        Font font, string text, double height, Tolerances tolerances, bool shaped = true, bool kerning = true, double lineSpaceScale = 1d, Option<uint> managedFontSerial = default)
        => IO.lift(() => Native.Sent(text, sent => Native.GeometryRows<rhino_glyph_mesh_metrics, (Mesh Geometry, double BoundaryArea, double TriangleArea, uint Errors, uint Warnings)>(
                text,
                (row, made) => Conversions.Required(made, subject: text).Bind(value => Conversions.Cast<Mesh>(value, text))
                    .Map(mesh => (mesh, row.boundary_area, row.triangle_area, row.errors, row.warnings)),
                rows => {
                    rhino_typeface typeface = new() { font = (ON_Font*)ConstPointer(font), managed_font_serial = Conversions.Unset(managedFontSerial) };
                    rhino_text_mesh_parameters parameters = new() {
                        height = height,
                        tolerance = tolerances.Absolute,
                        line_space_scale = lineSpaceScale,
                        layout = shaped ? rhino_text_layout.shaped : rhino_text_layout.code_points,
                        kerning = kerning,
                    };
                    return DocumentNative.rhino_text_mesh_create(&typeface, sent, &parameters, *rows);
                },
                font))
            .Bind(rows => Conversions.Required(rows.Head, subject: text))).OnMainThread;

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(AnnotationBase annotation, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => {
            static (Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text) Drawing(System.Collections.Generic.IEnumerable<Line> lines, Point3d[] corners)
                => (toSeq(lines).Filter(static line => line.IsValid).Strict(), [], toSeq(corners));

            return Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, scale).Bind(_ => annotation switch {
                LinearDimension linear when linear.GetTextRectangle(out Point3d[] text) && linear.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines)
                    => Drawing(lines, text),
                RadialDimension radial when radial.GetTextRectangle(out Point3d[] text) && radial.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines)
                    => Drawing(lines, text),
                Centermark mark when mark.GetDisplayLines(style, scale, out System.Collections.Generic.IEnumerable<Line> lines) => Drawing(lines, []),
                Dimension dimension and (AngularDimension or OrdinateDimension) => DimensionDisplay(dimension, style, scale),
                Leader leader => LeaderDisplay(leader, style, scale),
                TextEntity note => TextDisplay(note),
                Dimension => Fault.Of(RhinoReason.Declined, annotation.AnnotationType),
                _ => Fault.Of(RhinoReason.Unsupported, annotation.AnnotationType),
            });
        }).OnMainThread;

    private static unsafe Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> DimensionDisplay(Dimension dimension, DimensionStyle style, double scale)
        => Native.Value<rhino_dimension_display>(
                dimension.AnnotationType,
                display => DocumentNative.rhino_dimension_display_read(
                    (ON_Geometry*)Interop.NativeGeometryConstPointer(dimension), (ON_DimStyle*)Native.ConstPointer(style), scale, display),
                dimension, style)
            .Map(static display => (
                Lines: LanguageExt.Seq.createRange(((ReadOnlySpan<Line>)display.lines)[..checked((int)display.line_count)]),
                Arcs: LanguageExt.Seq.createRange(((ReadOnlySpan<Arc>)display.arcs)[..checked((int)display.arc_count)]),
                Text: Conversions.Present(display.has_text, display.text).Map(Corners).IfNone([])));

    private static Seq<Point3d> Corners(rhino_text_corners held) => LanguageExt.Seq.createRange((ReadOnlySpan<Point3d>)held.corners);

    private static Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> LeaderDisplay(Leader leader, DimensionStyle style, double scale) {
        Seq<Point3d> points = Conversions.Rows(leader.Points3D);
        Seq<Line> lines = points.Zip(points.Tail, static (start, end) => new Line(start, end)).Filter(static line => line.IsValid).Strict();
        Seq<Point3d> text = TextCorners(leader).IfNone(() => {
            Point2d attach = leader.GetTextPoint2d(style, scale);
            return attach.IsValid && leader.Plane.IsValid ? Seq(leader.Plane.PointAt(attach.X, attach.Y)) : [];
        });
        return (lines, Seq<Arc>(), text);
    }

    private static Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> TextDisplay(TextEntity note)
        => TextCorners(note)
            .Map(static corners => (Seq<Line>(), Seq<Arc>(), corners))
            .ToFin(Fault.Of(RhinoReason.Declined, note.AnnotationType))
            .BindFail(_ => note.Plane.IsValid && note.GetBoundingBox(note.Plane, out Box box).IsValid
                ? (Seq<Line>(), Seq<Arc>(), Seq(box.PointAt(0d, 0d, 0d), box.PointAt(1d, 0d, 0d), box.PointAt(1d, 1d, 0d), box.PointAt(0d, 1d, 0d)))
                : Fault.Of(RhinoReason.Declined, note.AnnotationType));

    private static unsafe Option<Seq<Point3d>> TextCorners(AnnotationBase annotation)
        => Native.Value<rhino_text_corners>(
                annotation.AnnotationType,
                corners => DocumentNative.rhino_annotation_text_corners_read((ON_Geometry*)Interop.NativeGeometryConstPointer(annotation), corners),
                annotation)
            .ToOption()
            .Map(static held => Corners(held).Filter(static point => point.IsValid).Strict())
            .Filter(static points => points.Count is 4);
}
