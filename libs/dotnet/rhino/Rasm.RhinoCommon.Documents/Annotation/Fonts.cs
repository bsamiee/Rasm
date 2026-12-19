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

public sealed record TextMeshOptions(bool Kerning = true, double LineSpaceScale = 1d, Option<uint> ManagedFontSerial = default);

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
        => Native.Available
            ? IO.lift(() => Native.Rows<rhino_font_metrics, FontMetrics>(
                    font.FamilyName,
                    static row => new FontMetrics(
                        row.ascent, row.descent, row.ascent_of_capital, row.line_space, row.glyph_scale,
                        row.units_per_em, row.managed_font_serial, row.is_substituted,
                        row.is_substituted ? Conversions.Present(Native.Text(row.substitute_name)) : None),
                    rows => DocumentNative.rhino_font_metrics_read((void*)FontConstPointer(font), *rows),
                    font)
                .Bind(rows => Conversions.Required(rows.Head, subject: font.FamilyName))).OnMainThread
            : IO.fail<FontMetrics>(Native.Unavailable);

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
            let unknown = dots.Filter(candidate => !installed.Exists(font =>
                StringComparer.OrdinalIgnoreCase.Equals(font.FamilyName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.EnglishFamilyName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.LogfontName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.PostScriptName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.FamilyPlusFaceName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.QuartetName, candidate)
                || StringComparer.OrdinalIgnoreCase.Equals(font.EnglishQuartetName, candidate))).Strict()
            select new MissingFontReading(None, Candidates(missing + unknown))).As().OnMainThread;

    private static Seq<string> Candidates(Seq<string> names) => toSeq(names.Filter(static name => !string.IsNullOrWhiteSpace(name)).Distinct(StringComparer.OrdinalIgnoreCase)).Strict();

    // --- [MESHES]

    public static IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances)
        => Mesh(font, text, height, tolerances, new TextMeshOptions());

    public static unsafe IO<TextMesh> Mesh(Font font, string text, double height, Tolerances tolerances, TextMeshOptions options)
        => IO.lift(() => Native.Available
                ? Fault.Unless(height is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, height)
                    .Bind(_ => Fault.Unless(options.LineSpaceScale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, options.LineSpaceScale))
                : Native.Unavailable)
            .Bind(_ => Scopes.Transfer(static () => new Mesh(), mesh => IO.lift(() =>
                Native.Value<rhino_glyph_mesh_metrics>(text, metrics => Native.Sent(font.FamilyName, family =>
                    Native.Sent(font.PostScriptName, postscript => Native.Sent(text, sent => {
                        rhino_typeface stated = new() {
                            family = family,
                            postscript_name = postscript,
                            line_space_scale = options.LineSpaceScale,
                            managed_font_serial = Conversions.Unset(options.ManagedFontSerial),
                            weight = (uint)font.Weight,
                            style = (uint)font.Style,
                            stretch = (uint)font.Stretch,
                            underlined = font.Underlined,
                            strikeout = font.Strikeout,
                            kerning = options.Kerning,
                        };
                        return DocumentNative.rhino_text_mesh_create(&stated, sent, height, tolerances.Absolute, (void*)Interop.NativeGeometryNonConstPointer(mesh), metrics);
                    }))), mesh, font)
                    .Map(found => new TextMesh(mesh, found.boundary_area, found.triangle_area, found.errors, found.warnings)))))
            .OnMainThread;
}
