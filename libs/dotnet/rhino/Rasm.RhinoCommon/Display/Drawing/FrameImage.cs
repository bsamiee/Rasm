using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record FrameMask {
    public sealed record WiresAlpha(Color Mask, Color Background, int Scale = 1) : FrameMask;
    public sealed record ObjectsAlpha(Color Mask, Color Background) : FrameMask;
    public sealed record Wires(Color Background, int Scale = 1) : FrameMask;
    public sealed record Specular(bool IgnoresTransparency = false) : FrameMask;

    internal rhino_frame_mask NativeRequest => this switch {
        WiresAlpha alpha => new() {
            kind = rhino_frame_mask_kind.wires_alpha, scale = alpha.Scale, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
        },
        ObjectsAlpha alpha => new() {
            kind = rhino_frame_mask_kind.objects_alpha, scale = 1, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
        },
        Wires wires => new() { kind = rhino_frame_mask_kind.wires, scale = wires.Scale, background = Native.Argb(wires.Background) },
        Specular specular => new() { kind = rhino_frame_mask_kind.specular, scale = 1, ignores_transparency = specular.IgnoresTransparency },
    };
}

public closed record FrameImage {
    public sealed record Depth(bool Inverted = false) : FrameImage;
    public sealed record Selection : FrameImage;
    public sealed record Masked(Size Size, Option<Guid> Mode, FrameMask Content) : FrameImage;

    public unsafe Fin<T> Read<T>(DisplayPipeline pipeline, Func<PixelView, T> read) {
        (Option<Guid> mode, rhino_frame_image request) = this switch {
            Depth depth => (None, new rhino_frame_image { kind = rhino_frame_image_kind.depth, inverts_depth = depth.Inverted }),
            Selection => (None, new rhino_frame_image { kind = rhino_frame_image_kind.selection }),
            Masked masked => (masked.Mode, new rhino_frame_image {
                kind = rhino_frame_image_kind.mask, mask = masked.Content.NativeRequest, width = masked.Size.Width, height = masked.Size.Height,
            }),
        };
        return Native.Sent(mode, id => Native.Rows<rhino_pixels, Fin<T>>(this, pixels => PixelView.Read(pixels, read), rows => {
            rhino_frame_image image = request;
            image.mode = id;
            return HostNative.rhino_frame_image_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &image, *rows);
        }, pipeline)).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, this))).Bind(static result => result);
    }
}
