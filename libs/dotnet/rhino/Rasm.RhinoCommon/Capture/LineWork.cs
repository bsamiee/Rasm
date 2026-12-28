using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum OverlayFeatures {
    None = (int)rhino_overlay_features_flags.none,
    Points = (int)rhino_overlay_features_flags.points,
    Lights = (int)rhino_overlay_features_flags.lights,
    MeshWires = (int)rhino_overlay_features_flags.mesh_wires,
    Isocurves = (int)rhino_overlay_features_flags.isocurves,
    Edges = (int)rhino_overlay_features_flags.edges,
    Text = (int)rhino_overlay_features_flags.text,
    Curves = (int)rhino_overlay_features_flags.curves,
    Annotations = (int)rhino_overlay_features_flags.annotations,
    SubDWires = (int)rhino_overlay_features_flags.subd_wires,
    SectionFill = (int)rhino_overlay_features_flags.section_fill,
    SectionBoundary = (int)rhino_overlay_features_flags.section_boundary,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class LineWork {
    public static IO<T> Read<T>(RhinoDoc doc, CameraView camera, Guid mode, OverlayFeatures features, Func<PixelView, T> read)
        => (from view in use(IO.lift(() => camera.In(doc.ModelUnits).Info()))
            from drawn in IO.lift(() => Captures.Image(camera, view, new() {
                layer = rhino_view_layer.lines, features = (rhino_overlay_features_flags)features, mode = mode, document = doc.RuntimeSerialNumber,
            }, image => PixelView.Read(image.pixels, read)))
            select drawn).Bracket().OnMainThread;

    public static IO<Memory2D<byte>> Coverage(RhinoDoc doc, CameraView camera, Guid mode, OverlayFeatures features)
        => Read(doc, camera, mode, features, static lines => new Memory2D<byte>(Coverage(lines), lines.Size.Height, lines.Size.Width));

    internal static byte[] Coverage(PixelView lines) {
        Size size = lines.Size;
        byte[] coverage = GC.AllocateUninitializedArray<byte>(size.Width * size.Height);
        for (int y = 0; y < size.Height; y++)
            lines.Row(y).AsSpan2D(size.Width, sizeof(uint)).GetColumn(sizeof(uint) - 1).CopyTo(coverage.AsSpan(y * size.Width, size.Width));
        return coverage;
    }
}
