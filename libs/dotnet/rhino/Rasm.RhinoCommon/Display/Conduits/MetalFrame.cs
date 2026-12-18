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
        => index >= 0 && index < Size.Height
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

    private readonly rhino_frame _facts;

    private MetalFrame(rhino_frame facts, Fin<IMTLDevice> device, Fin<IMTLCommandQueue> queue, Fin<IMTLRenderCommandEncoder> encoder, Option<ViewCaptureSettings> print)
        => (_facts, Device, Queue, Encoder, Print) = (facts, device, queue, encoder, print);

    // --- [FACTS]

    public Fin<IMTLDevice> Device { get; }
    public Fin<IMTLCommandQueue> Queue { get; }
    public Fin<IMTLRenderCommandEncoder> Encoder { get; }
    public Option<ViewCaptureSettings> Print { get; }
    public Option<double> ThicknessScale => _facts.flags.HasFlag(rhino_frame_flags.thick_display_active) ? _facts.thickness_scale : None;
    public bool Imprecise => _facts.flags.HasFlag(rhino_frame_flags.display_precision_error_greater);
    public bool RequiresCompleteDraw => _facts.flags.HasFlag(rhino_frame_flags.requires_complete_draw);
    public bool OverlayRedraw => _facts.flags.HasFlag(rhino_frame_flags.overlay_redraw);
    public bool Auxiliary => _facts.flags.HasFlag(rhino_frame_flags.auxiliary_pass);
    public uint Serial => _facts.serial;
    public uint StereoEye => _facts.stereo_eye;
    public uint FramesPerSecond => _facts.frames_per_second;

    // --- [PASSES]

    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats => ((MTLPixelFormat)_facts.color_pixel_formats[0], (MTLPixelFormat)_facts.color_pixel_formats[1]);
    public MTLPixelFormat DepthFormat => (MTLPixelFormat)_facts.depth_pixel_format;
    public MTLPixelFormat StencilFormat => (MTLPixelFormat)_facts.stencil_pixel_format;
    public nuint SampleCount => _facts.raster_sample_count;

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
           select new MetalFrame(
               facts,
               device.ToFin(Fault.Of(RhinoReason.Missing, typeof(IMTLDevice))),
               queue.ToFin(Fault.Of(RhinoReason.Missing, typeof(IMTLCommandQueue))),
               encoder.ToFin(Fault.Of(RhinoReason.Missing, typeof(IMTLRenderCommandEncoder))),
               print);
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
