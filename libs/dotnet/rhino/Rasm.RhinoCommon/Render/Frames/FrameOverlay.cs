using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;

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

    internal int PixelBytes
        => this switch {
            Rgba or Over => 4,
            Coverage => 1,
        };

    internal Option<ReadOnlyMemory2D<byte>> Seed
        => this switch {
            Over { Image: var image } => Some<ReadOnlyMemory2D<byte>>(image),
            Rgba or Coverage => None,
        };

    internal rhino_overlay_format Native
        => this switch {
            Rgba => rhino_overlay_format.rgba,
            Coverage => rhino_overlay_format.coverage,
            Over => rhino_overlay_format.combined,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameOverlay {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> Draw(RhinoDoc doc, CameraView camera, Guid displayMode, OverlayFeatures features, OverlayFormat format)
        => IO.lift(() => camera.Info().Bind(view => {
            using (view)
                return RenderChannel.Block(features, new Rectangle(System.Drawing.Point.Empty, camera.Pixels), format.PixelBytes, format.Seed,
                    pixels => Drawn(doc, view, displayMode, features, format, pixels), view);
        }))
            .OnMainThread;

    [SupportedOSPlatform("macos")]
    public static IO<TextureLease> Upload(RhinoDoc doc, CameraView camera, Guid displayMode, OverlayFeatures features, TexturePool textures)
        => from extent in IO.lift(PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height))
           from rows in Draw(doc, camera, displayMode, features, new OverlayFormat.Rgba())
           from texture in IO.lift(() => rows.TryGetMemory(out Memory<byte> pixels)
               ? new PixelView(extent, rows.Width, DisplayPixelFormat.Rgba8, pixels.Span).Upload(textures)
               : Fault.Of(RhinoReason.Mismatched, camera.Pixels))
           select texture;

    private static unsafe rhino_status Drawn(RhinoDoc doc, ViewInfo view, Guid displayMode, OverlayFeatures features, OverlayFormat format, rhino_pixels* pixels) {
        rhino_render_overlay overlay = new() {
            view = RenderFrame.Viewed(view),
            mode = displayMode,
            document = doc.RuntimeSerialNumber,
            features = (rhino_overlay_features_flags)features,
            format = format.Native,
        };
        return HostNative.rhino_render_overlay_read(&overlay, pixels);
    }
}
