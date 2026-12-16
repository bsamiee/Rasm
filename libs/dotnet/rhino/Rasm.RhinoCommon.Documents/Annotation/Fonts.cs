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

    public static IO<MissingFontReading> Missing(RhinoDoc doc)
        => iff(
                IO.lift(static () => Native.Available),
                Counted(doc),
                from objects in ObjectTarget.All.Every(ObjectType.Annotation | ObjectType.TextDot).In(doc)
                from styles in IO.lift(() => Conversions.Rows(doc.DimStyles).Filter(static style => !style.IsDeleted).Map(static style => style.Font).Strict())
                let geometry = objects.Choose(static item => Optional(item.Geometry)).Strict()
                let dots = toSeq(geometry.OfType<TextDot>().Select(static dot => dot.FontFace)).Filter(static face => !string.IsNullOrEmpty(face)).Strict()
                select new MissingFontReading(None, toSeq(
                        (styles + toSeq(geometry.OfType<AnnotationBase>()).Bind(static annotation => Seq(annotation.Font, annotation.FirstCharFont)))
                        .Filter(static font => font is { IsInstalled: false })
                        .Map(static font => Conversions.Present(font.PostScriptName).IfNone(font.FamilyName))
                        .Concat(dots.IsEmpty ? [] : dots.Except(Font.InstalledFonts().SelectMany(static font => new[] {
                            font.FamilyName, font.EnglishFamilyName, font.LogfontName, font.PostScriptName, font.FamilyPlusFaceName,
                        }), StringComparer.OrdinalIgnoreCase))
                        .Where(static name => !string.IsNullOrEmpty(name))
                        .Distinct(StringComparer.OrdinalIgnoreCase))
                    .Strict()))
            .As()
            .OnMainThread;

    private static unsafe IO<MissingFontReading> Counted(RhinoDoc doc)
        => IO.lift(() => Native.Rows<uint, rasm_rhino_text, string>(
                doc.RuntimeSerialNumber, Native.Text, (missing, rows) => DocumentNative.rasm_rhino_missing_fonts_read(doc.RuntimeSerialNumber, missing, rows))
            .Map(static read => new MissingFontReading(Some(read.Value), read.Rows)));

    // --- [MESHES]

    public static unsafe IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances)
        => Products.Transfer(static () => new Mesh(), mesh => IO.lift(() =>
                Native.Value<rasm_rhino_glyph_mesh_metrics>(text, metrics => Native.Sent(font.FamilyName, family => Native.Sent(text, sent => {
                    rasm_rhino_typeface stated = new() {
                        family = family,
                        weight = (uint)font.Weight,
                        style = (uint)font.Style,
                        stretch = (uint)font.Stretch,
                        underlined = font.Underlined,
                        strikeout = font.Strikeout,
                    };
                    return DocumentNative.rasm_rhino_text_mesh_create(&stated, sent, height, tolerances.Absolute, (void*)Interop.NativeGeometryNonConstPointer(mesh), metrics);
                })), mesh)
                    .Map(found => new TextMesh(mesh, found.boundary_area, found.triangle_area, found.errors, found.warnings))))
            .OnMainThread;
}
