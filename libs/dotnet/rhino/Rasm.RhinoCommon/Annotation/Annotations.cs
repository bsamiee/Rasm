using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MissingFontReading(Option<uint> RhinoCount, Seq<string> CandidateNames);

public sealed record TextMesh(Mesh Geometry, double BoundaryArea, double TriangleArea, uint Errors, uint Warnings);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {

    // --- [FONTS]

    public static IO<MissingFontReading> MissingFonts(RhinoDoc doc)
        => (OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc
            ? NativeMissingFonts(doc)
            : IO.lift(() => {
                Seq<GeometryBase> geometry = ObjectTarget.All(doc.Objects, ObjectType.Annotation | ObjectType.TextDot).Choose(static item => Optional(item.Geometry)).Strict();
                string[] dots = [.. geometry.OfType<TextDot>().Select(static dot => dot.FontFace).Where(static face => !string.IsNullOrEmpty(face))];
                IEnumerable<string> dotCandidates = dots.Length is 0 ? [] : dots.Except(Font.InstalledFonts().SelectMany(static font => new[] {
                    font.FamilyName, font.EnglishFamilyName, font.LogfontName, font.PostScriptName, font.FamilyPlusFaceName,
                }), StringComparer.OrdinalIgnoreCase);
                IEnumerable<string> candidates = Conversions.Rows(doc.DimStyles).Filter(static style => !style.IsDeleted).Map(static style => style.Font)
                    .Concat(geometry.OfType<AnnotationBase>().SelectMany(static annotation => new[] { annotation.Font, annotation.FirstCharFont }))
                    .Where(static font => font is { IsInstalled: false })
                    .Select(static font => Conversions.Present(font.PostScriptName).IfNone(font.FamilyName))
                    .Concat(dotCandidates).Where(static name => !string.IsNullOrEmpty(name)).Distinct(StringComparer.OrdinalIgnoreCase);
                return new MissingFontReading(None, toSeq(candidates).Strict());
            })).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe IO<MissingFontReading> NativeMissingFonts(RhinoDoc doc)
        => IO.lift(() => DocumentRows.Read<(uint Missing, nint Candidates, nuint Count), MissingFontReading>(
            doc.RuntimeSerialNumber,
            static found => new MissingFontReading(Some(found.Missing), toSeq(new ReadOnlySpan<rasm_rhino_document_text>((void*)found.Candidates, checked((int)found.Count)).ToArray()).Map(DocumentRows.Text).Strict()),
            context => NativeMethods.rasm_rhino_document_fonts_missing_read(doc.RuntimeSerialNumber, (void*)context, &ReceiveFonts)).Map(static readings => readings[0]));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveFonts(void* context, rasm_rhino_document_text* candidates, nuint count, uint missing) {
        (uint Missing, nint Candidates, nuint Count) found = (missing, (nint)candidates, count);
        DocumentRows.Deliver(context, &found, 1);
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<TextMesh> MeshText(Font font, string text, double height, double tolerance)
        => Products.Transfer(static () => new Mesh(), mesh =>
            IO.lift(() => {
                using StringWrapper source = new(text);
                Fin<rasm_rhino_glyph_mesh_metrics> metrics = Native.Invoke<rasm_rhino_glyph_mesh_metrics>(text, (_, value) => NativeMethods.rasm_rhino_document_text_meshes_read(
                    (void*)ConstPointer(font), (void*)source.ConstPointer, height, tolerance, (void*)Interop.NativeGeometryNonConstPointer(mesh), value));
                GC.KeepAlive(font);
                return metrics.Map(found => new TextMesh(mesh, found.boundary_area, found.triangle_area, found.errors, found.warnings));
            })).OnUiThread();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(Font font);

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Option<ComponentRef<DimensionStyle>> style, Seq<Step<DimensionStyle>> overrides, Func<DimensionStyle, T?> create, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : AnnotationBase
        => from parent in style.Match(Some: address => Rows.Find(doc.DimStyles, address), None: () => IO.lift(() => doc.DimStyles.Current))
           from annotation in Products.Of(() => create(parent), member, line)
           from overridden in unless(overrides.IsEmpty, DimensionStyles.Override(doc, annotation, overrides)).As()
           select annotation;

    [SupportedOSPlatform("macos")]
    public static unsafe Preference<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => Preference.Of(
            Native.Call<Guid>(doc.RuntimeSerialNumber, (_, layer) => NativeMethods.rasm_rhino_document_dimension_layer_read(doc.RuntimeSerialNumber, layer)).Map(Conversions.Present),
            layer => Native.Call<Unit>(doc.RuntimeSerialNumber, (_, _) => NativeMethods.rasm_rhino_document_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))),
            Some(Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber).Signal));

    [SupportedOSPlatform("macos")]
    public static IO<Guid> Add(RhinoDoc doc, AnnotationBase annotation, Option<Guid> page)
        => (from held in use(doc.CreateDefaultAttributes)
            from placed in IO.lift(() => { (held.Space, held.ViewportId) = (page.IsSome ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace, page.IfNone(Guid.Empty)); })
            from layer in DimensionLayer(doc).Read
            from layered in IO.lift(() => layer.Bind(dimension => Optional(doc.Layers.FindId(dimension))).Iter(row => held.LayerIndex = row.Index))
            from id in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(annotation, held))))
            select id).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Guid> Measured(
        RhinoDoc doc, DetailViewObject detail, Line span, Point3d through, Option<ComponentRef<DimensionStyle>> style, Seq<Step<DimensionStyle>> overrides)
        => (from page in IO.lift(() => (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / detail.DetailGeometry.PageToModelRatio))
            let points = (Start: page.Xform * span.From, End: page.Xform * span.To, Line: page.Xform * through)
            from dimension in use(Create(doc, style, overrides, parent => LinearDimension.Create(
                AnnotationType.Rotated, parent, Plane.WorldXY, Vector3d.XAxis, points.Start, points.End, points.Line, Math.Atan2(points.End.Y - points.Start.Y, points.End.X - points.Start.X))))
            from measured in IO.lift(() => { (dimension.DetailMeasured, dimension.DistanceScale) = (detail.Id, page.Scale); })
            from id in Add(doc, dimension, Some(detail.Attributes.ViewportId))
            select id).Bracket();

    // --- [EDITS]

    public static IO<Unit> Edit<T>(RhinoDoc doc, Guid id, Seq<Step<T>> steps) where T : AnnotationBase
        => (from resolved in ObjectTarget.Resolve<AnnotationObjectBase, T>(doc, id)
            from edited in Edits.Apply(Staged<T>(doc, id), resolved.Geometry, steps)
            select unit).Bracket().OnUiThread();

    public static IO<Unit> SaveOverrides(RhinoDoc doc, Guid id)
        => Edit(doc, id, [Rows.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy)).Write]);

    private static Stage<T> Staged<T>(RhinoDoc doc, Guid id) where T : AnnotationBase
        => new(
            Copy: live =>
                DimensionStyles.Parent(doc, live).Bind(parent => Products.Copied(live, staged => staged.ParentDimensionStyle = parent)),
            Unchanged: ReferenceEquals,
            Commit: (live, staged) =>
                from wrapped in IO.lift(() => staged.TextIsWrapped).Bind(shouldWrap => when(shouldWrap, IO.lift(staged.WrapText)).As())
                from replaced in Products.Accepted(() => doc.Objects.Replace(id, staged, ignoreModes: false))
                select live);

    // --- [TEXT]

    public static IO<string> Text(RhinoDoc doc, DimensionObject owner)
        => (from style in DimensionStyles.Effective(doc, owner.AnnotationGeometry, None)
            let units = owner.Attributes.Space is ActiveSpace.PageSpace ? doc.PageUnits : doc.ModelUnits
            from text in IO.lift(Fin<string> () => owner.AnnotationGeometry switch {
                LinearDimension linear => linear.GetDistanceDisplayText(units, style),
                AngularDimension angular => angular.GetAngleDisplayText(style),
                RadialDimension radial => radial.GetDistanceDisplayText(units, style),
                OrdinateDimension ordinate => ordinate.GetDistanceDisplayText(units, style),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            select text).Bracket();

    public static IO<Transform> TextTransform(AnnotationBase annotation, DimensionStyle style, double scale, Option<RhinoViewport> viewport)
        => viewport.Traverse(static view => use(() => new ViewportInfo(view))).As().Bind(info => IO.lift(Fin<Transform> () => annotation switch {
            Dimension dimension => Conversions.Required(info).Map(view => dimension.GetTextTransform(view, style, scale, style.DrawForward)),
            TextEntity text => info.Match(Some: view => text.GetTextTransform(view, scale, style), None: () => text.GetTextTransform(scale, style)),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        })).Bracket();

    public static IO<Seq<Seq<T>>> Outlines<T>(RhinoDoc doc, TextEntity text, Option<Transform> placement, Func<TextEntity, DimensionStyle, IO<Seq<Seq<T>>>> create) where T : GeometryBase
        => (from copy in use(Products.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Products.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from created in create(copy, style)
            select created).Bracket();

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(map.Chunk(size: 3)).Map(static run => (Run: run[0], Start: run[1], Length: run[2])).Strict());
            }
        }
    }

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(Dimension dimension, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => dimension switch {
            LinearDimension linear => Shown(linear.GetTextRectangle(out Point3d[] corners), corners, linear.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            RadialDimension radial => Shown(radial.GetTextRectangle(out Point3d[] corners), corners, radial.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            OrdinateDimension ordinate => Shown(ordinate.GetTextRectangle(out Point3d[] corners), corners, ordinate.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            AngularDimension angular => Shown(angular.GetTextRectangle(out Point3d[] corners), corners, angular.GetDisplayLines(style, scale, out Line[] lines, out Arc[] arcs), lines, arcs),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        });

    private static Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Shown(bool texted, Point3d[] corners, bool lined, IEnumerable<Line> lines, IEnumerable<Arc> arcs)
        => Fault.Unless(texted && lined, RhinoReason.Declined, (texted, lined))
            .Map(_ => (toSeq(lines).Filter(static line => line.IsValid).Strict(), toSeq(arcs).Filter(static arc => arc.IsValid).Strict(), toSeq(corners)));

    public static IO<T> Display<T>(Hatch hatch, HatchPattern pattern, double scale, Func<(Seq<Curve> Bounds, Seq<Line> Lines, Option<Brep> Solid), IO<T>> body)
        => (from display in Products.Acquired(
                IO.lift(() => {
                    hatch.CreateDisplayGeometry(pattern, scale, out Curve[] bounds, out Line[] lines, out Brep solid);
                    return (Bounds: bounds, Lines: lines, Solid: solid);
                }),
                static made => IO.lift(() => (Conversions.Rows<GeometryBase>(made.Bounds) + Optional<GeometryBase>(made.Solid).ToSeq()).Iter(static part => part.Dispose())))
            from bounds in Products.Many(() => display.Bounds)
            from solid in Products.Maybe(() => display.Solid)
            from value in body((bounds, toSeq(display.Lines), solid))
            select value).Bracket();
}
