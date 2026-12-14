using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MissingFontReading(Option<uint> RhinoCount, Seq<string> CandidateNames);

public sealed record TextMesh(Mesh Geometry, double BoundaryArea, double TriangleArea, uint Errors, uint Warnings);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnnotationFonts {

    // --- [MISSING]

    public static IO<MissingFontReading> MissingFonts(RhinoDoc doc)
        => (Native.Available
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
        => IO.lift(() => NativeRows.Read<(uint Missing, nint Candidates, nuint Count), MissingFontReading>(
            doc.RuntimeSerialNumber,
            static found => new MissingFontReading(Some(found.Missing), toSeq(new ReadOnlySpan<rasm_rhino_document_text>((void*)found.Candidates, checked((int)found.Count)).ToArray()).Map(NativeRows.Text).Strict()),
            context => NativeMethods.rasm_rhino_document_fonts_missing_read(doc.RuntimeSerialNumber, (void*)context, &ReceiveFonts)).Map(static readings => readings[0]));

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveFonts(void* context, rasm_rhino_document_text* candidates, nuint count, uint missing) {
        (uint Missing, nint Candidates, nuint Count) found = (missing, (nint)candidates, count);
        NativeRows.Deliver(context, &found, 1);
    }

    // --- [MESHES]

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
}
