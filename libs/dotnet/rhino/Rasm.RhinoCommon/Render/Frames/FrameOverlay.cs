using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class FrameOverlay {
    public static IO<Memory2D<byte>> Over(RhinoDoc doc, CameraView camera, Guid mode, OverlayFeatures features, ReadOnlyMemory2D<byte> rgba, Option<Guid> viewport = default)
        => (from view in use(IO.lift(() => camera.In(doc.ModelUnits).Info()))
            from placed in IO.lift(() => viewport.Iter(id => view.Viewport.Id = id))
            from laid in IO.lift(() => Laid(doc, view, camera.Pixels, mode, features, rgba))
            select laid).Bracket().OnMainThread;

    private static unsafe Fin<Memory2D<byte>> Laid(RhinoDoc doc, ViewInfo view, Size size, Guid mode, OverlayFeatures features, ReadOnlyMemory2D<byte> rgba)
        => RenderChannel.Block(features, new Rectangle(System.Drawing.Point.Empty, size), sizeof(uint), Some(rgba), pixels => {
            rhino_render_overlay overlay = new() {
                view = Captures.Viewed(view), mode = mode, document = doc.RuntimeSerialNumber, features = (rhino_overlay_features_flags)features, width = size.Width, height = size.Height,
            };
            pixels->format = rhino_pixel_format.rgba8;
            return HostNative.rhino_render_overlay_combine(&overlay, pixels);
        }, view);
}
