using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MissingFontReading(Option<uint> RhinoCount, Seq<string> CandidateNames);

public sealed record TextMesh(Mesh Geometry, double BoundaryArea, double TriangleArea, uint Errors, uint Warnings);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Fonts {

    // --- [MISSING]

    public static unsafe IO<MissingFontReading> Missing(RhinoDoc doc)
        => iff(IO.lift(static () => Native.Available),
            IO.lift(() => Native.Rows<uint, rhino_text, string>(doc.RuntimeSerialNumber, Native.Text,
                (missing, rows) => DocumentNative.rhino_missing_fonts_read(doc.RuntimeSerialNumber, missing, rows))
                .Map(static read => new MissingFontReading(Some(read.Value), Candidates(read.Rows)))),
            from objects in ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.TextDot).In(doc)
            let geometry = objects.Choose(static item => Optional(item.Geometry)).Strict()
            let styles = DimensionStyles.Table.Live(doc).Map(static style => style.Font)
            let fonts = styles + toSeq(geometry.OfType<AnnotationBase>()).Bind(static annotation => Seq(annotation.Font, annotation.FirstCharFont))
            let missing = fonts.Filter(static font => font is { IsInstalled: false })
                .Map(static font => Conversions.Present(font.PostScriptName).IfNone(() => font.FamilyName))
            let dots = Candidates(toSeq(geometry.OfType<TextDot>()).Map(static dot => dot.FontFace))
            let unknown = dots.IsEmpty ? Seq<string>() : toSeq(dots.Except(Font.InstalledFonts().SelectMany(static font => new[] {
                font.FamilyName, font.EnglishFamilyName, font.LogfontName, font.PostScriptName, font.FamilyPlusFaceName, font.QuartetName, font.EnglishQuartetName,
            }), StringComparer.OrdinalIgnoreCase))
            select new MissingFontReading(None, Candidates(missing + unknown))).As().OnMainThread;

    private static Seq<string> Candidates(Seq<string> names)
        => toSeq(names.Filter(static name => !string.IsNullOrWhiteSpace(name)).Distinct(StringComparer.OrdinalIgnoreCase)).Strict();

    // --- [MESHES]

    public static unsafe IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances)
        => IO.lift(Fault.Unless(height is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, height))
            .Bind(_ => Products.Transfer(static () => new Mesh(), mesh => IO.lift(() =>
                Native.Value<rhino_glyph_mesh_metrics>(text, metrics => Native.Sent(font.FamilyName, family => Native.Sent(text, sent => {
                    rhino_typeface stated = new() {
                        family = family,
                        weight = (uint)font.Weight,
                        style = (uint)font.Style,
                        stretch = (uint)font.Stretch,
                        underlined = font.Underlined,
                        strikeout = font.Strikeout,
                    };
                    return DocumentNative.rhino_text_mesh_create(&stated, sent, height, tolerances.Absolute, (void*)Interop.NativeGeometryNonConstPointer(mesh), metrics);
                })), mesh)
                    .Map(found => new TextMesh(mesh, found.boundary_area, found.triangle_area, found.errors, found.warnings)))))
            .OnMainThread;
}
