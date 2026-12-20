using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Output;
using Rhino;

namespace Rasm.RhinoCommon.Render.Frames;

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

// --- [MODELS] --------------------------------------------------------------------------

public closed record OverlayFormat {
    public sealed record Rgba : OverlayFormat;
    public sealed record Coverage : OverlayFormat;
    public sealed record Over(Memory2D<byte> Image) : OverlayFormat;

    internal (rhino_overlay_format Format, int PixelBytes, Option<ReadOnlyMemory2D<byte>> Seed) Layout
        => this switch {
            Rgba => (rhino_overlay_format.rgba, sizeof(uint), None),
            Coverage => (rhino_overlay_format.coverage, sizeof(byte), None),
            Over { Image: var image } => (rhino_overlay_format.combined, sizeof(uint), Some<ReadOnlyMemory2D<byte>>(image)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class FrameOverlay {
    public static IO<Memory2D<byte>> Draw(RhinoDoc doc, CameraView camera, Guid displayMode, OverlayFeatures features, OverlayFormat format)
        => IO.lift(() => Draw(doc, camera.In(doc.ModelUnits), None, displayMode, features, format)).OnMainThread;

    public static IO<Memory2D<byte>> Draw(RhinoDoc doc, CaptureRegistration registration, Guid displayMode, OverlayFeatures features, OverlayFormat format)
        => Viewports.With(doc, new ViewportTarget.Id(registration.Viewport), row =>
            from model in IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model, RhinoReason.Unsupported, registration.Viewport))
            from current in registration.Validate(doc, row.Viewport)
            from drawn in IO.lift(() => Draw(doc, registration.Camera, Some(registration.Viewport), displayMode, features, format))
            select drawn).OnMainThread;

    public static IO<TextureLease> Upload(RhinoDoc doc, CameraView camera, Guid displayMode, OverlayFeatures features, TexturePool textures)
        => Upload(Draw(doc, camera, displayMode, features, new OverlayFormat.Rgba()), textures);

    public static IO<TextureLease> Upload(RhinoDoc doc, CaptureRegistration registration, Guid displayMode, OverlayFeatures features, TexturePool textures)
        => Upload(Draw(doc, registration, displayMode, features, new OverlayFormat.Rgba()), textures);

    private static IO<TextureLease> Upload(IO<Memory2D<byte>> draw, TexturePool textures)
        => from rows in draw
           from extent in IO.lift(PixelExtent.Validated(rows.Width / sizeof(uint), rows.Height))
           from texture in IO.lift(() => rows.TryGetMemory(out Memory<byte> pixels)
               ? new PixelView(extent, rows.Width, DisplayPixelFormat.Rgba8, pixels.Span).Upload(textures)
               : Fault.Of(RhinoReason.Mismatched, extent))
           select texture;

    private static unsafe Fin<Memory2D<byte>> Draw(RhinoDoc doc, CameraView camera, Option<Guid> viewport, Guid displayMode, OverlayFeatures features, OverlayFormat format)
        => camera.Info().Bind(view => {
            using (view) {
                viewport.Iter(id => view.Viewport.Id = id);
                (rhino_overlay_format native, int bytes, Option<ReadOnlyMemory2D<byte>> seed) = format.Layout;
                return RenderChannel.Block(features, new Rectangle(System.Drawing.Point.Empty, camera.Pixels), bytes, seed, pixels => {
                    rhino_render_overlay overlay = new() {
                        view = RenderFrame.Viewed(view), mode = displayMode, document = doc.RuntimeSerialNumber,
                        features = (rhino_overlay_features_flags)features, format = native,
                    };
                    return HostNative.rhino_render_overlay_read(&overlay, pixels);
                }, view);
            }
        });
}
