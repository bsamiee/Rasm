using System.Drawing;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public readonly ref struct PixelView {
    internal PixelView(Size size, int stride, DisplayPixelFormat format, ReadOnlySpan<byte> bytes, bool bottomUp = false) {
        Size = size;
        Stride = stride;
        Format = format;
        Bytes = bytes;
        BottomUp = bottomUp;
    }

    public Size Size { get; }
    public int Stride { get; }
    public bool BottomUp { get; }
    public DisplayPixelFormat Format { get; }
    public ReadOnlySpan<byte> Bytes { get; }

    public ReadOnlySpan<byte> Row(int index)
        => (uint)index < (uint)Size.Height
            ? Bytes.Slice((BottomUp ? Size.Height - 1 - index : index) * Stride, Size.Width * Format.Layout.GetBytesPerPixel())
            : throw new ArgumentOutOfRangeException(nameof(index));

    internal static unsafe Fin<T> Read<T>(rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet(pixels.format, out DisplayPixelFormat? format) && pixels.pixel_size == format.Layout.GetBytesPerPixel()
            ? format.Stride(pixels.region.Size, pixels.stride, pixels.length).Bind(stride => pixels.data is null
                ? Fault.Of(RhinoReason.Missing, pixels.region)
                : Try.lift(() => read(new PixelView(pixels.region.Size, stride, format, new ReadOnlySpan<byte>(pixels.data, (int)pixels.length), pixels.bottom_up))).Run())
            : Fault.Of(RhinoReason.Mismatched, (pixels.format, pixels.pixel_size));
}

[SupportedOSPlatform("macos")]
public sealed class MetalFrame {

    private MetalFrame() { }

    // --- [FACTS]

    private rhino_frame_flags Flags { get; init; }
    private double Scale { get; init; }

    public Option<IMTLDevice> Device { get; private init; }
    public Option<IMTLCommandQueue> Queue { get; private init; }
    public Option<IMTLRenderCommandEncoder> Encoder { get; private init; }
    public Option<ViewCaptureSettings> Print { get; private init; }
    public Option<double> ThicknessScale => Flags.HasFlag(rhino_frame_flags.thick_display_active) ? Scale : None;
    public bool Imprecise => Flags.HasFlag(rhino_frame_flags.display_precision_error_greater);
    public bool RequiresCompleteDraw => Flags.HasFlag(rhino_frame_flags.requires_complete_draw);
    public bool OverlayRedraw => Flags.HasFlag(rhino_frame_flags.overlay_redraw);
    public bool Auxiliary => Flags.HasFlag(rhino_frame_flags.auxiliary_pass);
    public uint Serial { get; private init; }
    public uint StereoEye { get; private init; }
    public uint FramesPerSecond { get; private init; }

    // --- [PASSES]

    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats { get; private init; }
    public MTLPixelFormat DepthFormat { get; private init; }
    public MTLPixelFormat StencilFormat { get; private init; }
    public nuint SampleCount { get; private init; }

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        descriptor.ColorAttachments[0].PixelFormat = ColorFormats.First;
        descriptor.ColorAttachments[1].PixelFormat = ColorFormats.Second;
        descriptor.DepthAttachmentPixelFormat = DepthFormat;
        descriptor.StencilAttachmentPixelFormat = StencilFormat;
        descriptor.RasterSampleCount = SampleCount;
    }

    // --- [READING]

    public static unsafe IO<MetalFrame> Read(DisplayPipeline pipeline, double tolerance)
        => from facts in IO.lift(() => Native.Value<rhino_frame>(
               pipeline.Viewport.Id, frame => HostNative.rhino_frame_read((void*)Interop.NativeNonConstPointer(pipeline), tolerance, frame), pipeline))
           from device in Scopes.Acquired(Calls.Maybe(() => Runtime.GetINativeObject<IMTLDevice>((nint)facts.device, owns: false)))
           from queue in Scopes.Acquired(Calls.Maybe(() => Runtime.GetINativeObject<IMTLCommandQueue>((nint)facts.command_queue, owns: false)))
           from encoder in Scopes.Acquired(Calls.Maybe(() => Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)facts.render_encoder, owns: false)))
           from print in Scopes.Acquired(Calls.Maybe(() => Interop.ViewCaptureFromPointer((nint)facts.print_info)))
           select new MetalFrame {
               Device = device,
               Queue = queue,
               Encoder = encoder,
               Flags = facts.flags,
               Scale = facts.thickness_scale,
               Print = print,
               Serial = facts.serial,
               StereoEye = facts.stereo_eye,
               FramesPerSecond = facts.frames_per_second,
               ColorFormats = ((MTLPixelFormat)facts.color_pixel_formats[0], (MTLPixelFormat)facts.color_pixel_formats[1]),
               DepthFormat = (MTLPixelFormat)facts.depth_pixel_format,
               StencilFormat = (MTLPixelFormat)facts.stencil_pixel_format,
               SampleCount = facts.raster_sample_count,
           };
}

public closed record FrameImage {
    public sealed record Depth(bool Inverted = false) : FrameImage;
    public sealed record Selection : FrameImage;
    public sealed record WiresAlpha(Size Size, Option<Guid> Mode, Color Mask, Color Background, int Scale = 1) : FrameImage;
    public sealed record ObjectsAlpha(Size Size, Option<Guid> Mode, Color Mask, Color Background) : FrameImage;
    public sealed record Wires(Size Size, Option<Guid> Mode, Color Background, int Scale = 1) : FrameImage;
    public sealed record Specular(Size Size, Option<Guid> Mode, bool IgnoresTransparency = false) : FrameImage;

    public unsafe Fin<T> Read<T>(DisplayPipeline pipeline, Func<PixelView, T> read) {
        (Option<Guid> mode, rhino_frame_image request) = this switch {
            Depth depth => (None, new rhino_frame_image { kind = rhino_frame_image_kind.depth, inverts_depth = depth.Inverted }),
            Selection => (None, new rhino_frame_image { kind = rhino_frame_image_kind.selection }),
            WiresAlpha alpha => (alpha.Mode, Requested(rhino_frame_image_kind.wires_alpha, alpha.Size, alpha.Scale, alpha.Background, alpha.Mask)),
            ObjectsAlpha alpha => (alpha.Mode, Requested(rhino_frame_image_kind.objects_alpha, alpha.Size, 1, alpha.Background, alpha.Mask)),
            Wires wires => (wires.Mode, Requested(rhino_frame_image_kind.wires, wires.Size, wires.Scale, wires.Background)),
            Specular specular => (specular.Mode, new rhino_frame_image {
                kind = rhino_frame_image_kind.specular,
                width = specular.Size.Width,
                height = specular.Size.Height,
                scale = 1,
                ignores_transparency = specular.IgnoresTransparency,
            }),
        };
        return Native.Sent(mode, id => Native.Rows<rhino_pixels, Fin<T>>(this, pixels => PixelView.Read(pixels, read), rows => {
            rhino_frame_image image = request;
            image.mode = id;
            return HostNative.rhino_frame_image_read((void*)Interop.NativeNonConstPointer(pipeline), &image, *rows);
        }, pipeline)).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, this))).Bind(static result => result);
    }

    private static rhino_frame_image Requested(rhino_frame_image_kind kind, Size size, int scale, Color background, Color mask = default)
        => new() { kind = kind, width = size.Width, height = size.Height, scale = scale, mask = Native.Argb(mask), background = Native.Argb(background) };
}
