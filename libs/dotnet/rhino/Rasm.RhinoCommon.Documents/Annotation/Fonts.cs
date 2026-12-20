using System.Runtime.CompilerServices;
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

public enum TextMeshLayout {
    Shaped = (int)rhino_text_layout.shaped,
    CodePoints = (int)rhino_text_layout.code_points,
}

public sealed record TextMeshOptions(bool Kerning = true, double LineSpaceScale = 1d, Option<uint> ManagedFontSerial = default) {
    public TextMeshLayout Layout { get; init; } = TextMeshLayout.Shaped;
}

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

public static class Fonts {

    // --- [HOST_ACCESSORS]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    internal static extern nint FontConstPointer(Font font);

    // --- [QUERIES]

    public static IO<Seq<FontQuartet>> Quartets() => IO.lift(static () => Conversions.Rows(Font.InstalledFontsAsQuartets())).OnMainThread;

    public static IO<Font> FromQuartet(string quartetName, bool bold = false, bool italic = false)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(quartetName), RhinoReason.Unqualified, quartetName))
            .Bind(_ => Calls.Of(() => Font.FromQuartetProperties(quartetName, bold, italic))).OnMainThread;

    public static IO<Font> FromRichText(string richTextFontName, bool bold = false, bool italic = false, bool underlined = false, bool strikethrough = false)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(richTextFontName), RhinoReason.Unqualified, richTextFontName))
            .Bind(_ => Calls.Of(() => Font.FromRichTextProperties(richTextFontName, bold, italic, underlined, strikethrough))).OnMainThread;

    public static IO<Option<Font>> Substitute(Font font) => IO.lift(() => Optional(font.GetSubstituteFont())).OnMainThread;

    public static bool IsSingleStroke(Font font) => font.IsSingleStrokeFont;

    public static bool IsEngraving(Font font) => font.IsEngravingFont;

    public static bool IsSimulated(Font font) => font.IsSimulated;

    public static unsafe IO<FontMetrics> Metrics(Font font)
        => unitIO.Bind(_ => Native.Available
            ? IO.lift(() => Native.Rows<rhino_font_metrics, FontMetrics>(
                    font.FamilyName,
                    static row => new FontMetrics(
                        row.ascent, row.descent, row.ascent_of_capital, row.line_space, row.glyph_scale,
                        row.units_per_em, row.managed_font_serial, row.is_substituted,
                        row.is_substituted ? Conversions.Present(Native.Text(row.substitute_name)) : None),
                    rows => DocumentNative.rhino_font_metrics_read((void*)FontConstPointer(font), *rows),
                    font)
                .Bind(rows => Conversions.Required(rows.Head, subject: font.FamilyName)))
            : IO.fail<FontMetrics>(Native.Unavailable)).OnMainThread;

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
            let installed = dots.IsEmpty ? Seq<Font>() : Conversions.Rows(Font.InstalledFonts())
            let names = installed.Bind(static font => Seq(font.FamilyName, font.EnglishFamilyName, font.LogfontName, font.PostScriptName,
                font.FamilyPlusFaceName, font.QuartetName, font.EnglishQuartetName, font.RichTextFontName)).ToHashSet(StringComparer.OrdinalIgnoreCase)
            let unknown = dots.Filter(candidate => !names.Contains(candidate))
            select new MissingFontReading(None, Candidates(missing + unknown))).As().OnMainThread;

    private static Seq<string> Candidates(Seq<string> names) => toSeq(names.Filter(static name => !string.IsNullOrWhiteSpace(name)).Distinct(StringComparer.OrdinalIgnoreCase)).Strict();

    // --- [MESHES]

    public static IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances)
        => Mesh(font, text, height, tolerances, new TextMeshOptions());

    public static IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances, TextMeshOptions options)
        => unitIO.Bind(_ => Native.Available
            ? Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() => MeshInto(mesh, font, text, height, tolerances, options)))
            : IO.fail<TextMesh>(Native.Unavailable)).OnMainThread;

    private static unsafe Fin<TextMesh> MeshInto(Mesh mesh, Font font, string text, double height, Tolerances tolerances, TextMeshOptions options)
        => Native.Value<rhino_glyph_mesh_metrics>(text, metrics => Native.Sent(text, sent => {
            rhino_text_mesh_parameters parameters = new() {
                height = height,
                tolerance = tolerances.Absolute,
                line_space_scale = options.LineSpaceScale,
                layout = (rhino_text_layout)options.Layout,
                managed_font_serial = Conversions.Unset(options.ManagedFontSerial),
                kerning = options.Kerning,
            };
            return DocumentNative.rhino_font_mesh_create((void*)FontConstPointer(font), sent, &parameters, (void*)Interop.NativeGeometryNonConstPointer(mesh), metrics);
        }), mesh, font)
            .Map(found => new TextMesh(mesh, found.boundary_area, found.triangle_area, found.errors, found.warnings));
}
