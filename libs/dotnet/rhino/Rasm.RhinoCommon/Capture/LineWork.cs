using System.ComponentModel;
using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
    [Description("Lines of the model from a camera of its own, alone or laid over a picture of the camera's size in RGBA. A viewport gives them its own layers and clipping")]
    public static IO<T> Read<T>(RhinoDoc doc, CameraView camera, Guid mode, OverlayFeatures features, Func<PixelView, T> read,
        Option<ReadOnlyMemory2D<byte>> over = default, Option<Guid> viewport = default)
        => (from sized in IO.lift(Fault.Unless(over.ForAll(picture => picture.Height == camera.Pixels.Height && picture.Width == (long)camera.Pixels.Width * sizeof(uint)),
                RhinoReason.Mismatched, camera.Pixels))
            from view in use(IO.lift(() => camera.In(doc.ModelUnits).Info()))
            from placed in IO.lift(() => viewport.Iter(id => view.Viewport.Id = id))
            from drawn in IO.lift(() => Laid(camera.Pixels, view, new rhino_view_capture {
                layer = rhino_view_layer.lines, features = (rhino_overlay_features_flags)features, mode = mode, document = doc.RuntimeSerialNumber,
            }, over, read))
            select drawn).Bracket().OnMainThread;

    private static unsafe Fin<T> Laid<T>(Size size, ViewInfo view, rhino_view_capture request, Option<ReadOnlyMemory2D<byte>> over, Func<PixelView, T> read) {
        byte[] copied = GC.AllocateUninitializedArray<byte>(over.Match(Some: static picture => (int)picture.Length, None: static () => 0));
        over.Iter(picture => picture.Span.CopyTo(copied));
        fixed (byte* data = copied) {
            rhino_pixels picture = new() {
                data = data, length = (nuint)copied.Length, stride = (nuint)(size.Width * sizeof(uint)), region = new Rectangle(System.Drawing.Point.Empty, size),
                format = rhino_pixel_format.rgba8, pixel_size = sizeof(uint),
            };
            return Captures.Image(size, view, request with { lines_over = over.IsSome ? &picture : null }, image => PixelView.Read(image.pixels, read));
        }
    }
}
