using System.Drawing;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;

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

    internal static unsafe Fin<T> Read<T>(rasm_rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet(pixels.format, out DisplayPixelFormat? format)
            ? read(new PixelView(pixels.region.Size, checked((int)pixels.stride), format, new ReadOnlySpan<byte>(pixels.data, checked((int)pixels.length)), pixels.bottom_up))
            : Fault.Of(RhinoReason.Mismatched, (Type: typeof(DisplayPixelFormat), Key: pixels.format));
}

[SupportedOSPlatform("macos")]
public sealed record MetalFrame {

    // --- [FACTS]

    private nint DeviceHandle { get; init; }
    private nint QueueHandle { get; init; }
    private nint EncoderHandle { get; init; }
    private rasm_rhino_frame_flags Flags { get; init; }
    private double Scale { get; init; }

    public Option<IMTLDevice> Device => Optional(Runtime.GetINativeObject<IMTLDevice>(DeviceHandle, owns: false));
    public Option<IMTLCommandQueue> Queue => Optional(Runtime.GetINativeObject<IMTLCommandQueue>(QueueHandle, owns: false));
    public Option<IMTLRenderCommandEncoder> Encoder => Optional(Runtime.GetINativeObject<IMTLRenderCommandEncoder>(EncoderHandle, owns: false));
    public Option<ViewCaptureSettings> Print { get; private init; }
    public Option<double> ThicknessScale => Flags.HasFlag(rasm_rhino_frame_flags.thick_display_active) ? Scale : None;
    public bool Imprecise => Flags.HasFlag(rasm_rhino_frame_flags.display_precision_error_greater);
    public bool RequiresCompleteDraw => Flags.HasFlag(rasm_rhino_frame_flags.requires_complete_draw);
    public bool OverlayRedraw => Flags.HasFlag(rasm_rhino_frame_flags.overlay_redraw);
    public bool Auxiliary => Flags.HasFlag(rasm_rhino_frame_flags.auxiliary_pass);
    public uint Serial { get; private init; }
    public uint StereoEye { get; private init; }
    public uint FramesPerSecond { get; private init; }

    // --- [PASSES]

    private (uint First, uint Second) Colors { get; init; }
    private uint Depth { get; init; }
    private uint Stencil { get; init; }

    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats => ((MTLPixelFormat)Colors.First, (MTLPixelFormat)Colors.Second);
    public MTLPixelFormat DepthFormat => (MTLPixelFormat)Depth;
    public MTLPixelFormat StencilFormat => (MTLPixelFormat)Stencil;
    public nuint SampleCount { get; private init; }

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        descriptor.ColorAttachments[0].PixelFormat = ColorFormats.First;
        descriptor.ColorAttachments[1].PixelFormat = ColorFormats.Second is MTLPixelFormat.Invalid ? descriptor.ColorAttachments[1].PixelFormat : ColorFormats.Second;
        descriptor.DepthAttachmentPixelFormat = DepthFormat;
        descriptor.StencilAttachmentPixelFormat = StencilFormat;
        descriptor.RasterSampleCount = SampleCount;
    }

    // --- [READING]

    public static unsafe IO<MetalFrame> Read(DisplayPipeline pipeline, double tolerance)
        => from facts in IO.lift(() => Native.Value<rasm_rhino_frame>(
               pipeline.Viewport.Id, frame => HostNative.rasm_rhino_frame_read((void*)Interop.NativeNonConstPointer(pipeline), tolerance, frame), pipeline))
           from print in Products.Acquired(IO.lift(() => Optional(Interop.ViewCaptureFromPointer((nint)facts.print_info))))
           select Framed(facts, print);

    private static unsafe MetalFrame Framed(rasm_rhino_frame facts, Option<ViewCaptureSettings> print)
        => new() {
            DeviceHandle = (nint)facts.device,
            QueueHandle = (nint)facts.command_queue,
            EncoderHandle = (nint)facts.render_encoder,
            Flags = facts.flags,
            Scale = facts.thickness_scale,
            Print = print,
            Serial = facts.serial,
            StereoEye = facts.stereo_eye,
            FramesPerSecond = facts.frames_per_second,
            Colors = (facts.color_pixel_formats[0], facts.color_pixel_formats[1]),
            Depth = facts.depth_pixel_format,
            Stencil = facts.stencil_pixel_format,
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

    private Option<Guid> DisplayMode
        => this switch {
            WiresAlpha { Mode: var mode } => mode,
            ObjectsAlpha { Mode: var mode } => mode,
            Wires { Mode: var mode } => mode,
            Specular { Mode: var mode } => mode,
            Depth or Selection => None,
        };

    public unsafe Fin<T> Read<T>(DisplayPipeline pipeline, Func<PixelView, T> read)
        => Native.Sent(DisplayMode, mode => Native.Rows<rasm_rhino_pixels, Fin<T>>(this, pixels => PixelView.Read(pixels, read), rows => {
            rasm_rhino_frame_image image = this switch {
                Depth { Inverted: var inverted } => new() { kind = rasm_rhino_frame_image_kind.depth, inverts_depth = inverted },
                Selection => new() { kind = rasm_rhino_frame_image_kind.selection },
                WiresAlpha alpha => new() {
                    kind = rasm_rhino_frame_image_kind.wires_alpha, mode = mode,
                    width = alpha.Size.Width, height = alpha.Size.Height, scale = alpha.Scale, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
                },
                ObjectsAlpha alpha => new() {
                    kind = rasm_rhino_frame_image_kind.objects_alpha, mode = mode,
                    width = alpha.Size.Width, height = alpha.Size.Height, scale = 1, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
                },
                Wires wires => new() {
                    kind = rasm_rhino_frame_image_kind.wires, mode = mode,
                    width = wires.Size.Width, height = wires.Size.Height, scale = wires.Scale, background = Native.Argb(wires.Background),
                },
                Specular specular => new() {
                    kind = rasm_rhino_frame_image_kind.specular, mode = mode,
                    width = specular.Size.Width, height = specular.Size.Height, scale = 1, ignores_transparency = specular.IgnoresTransparency,
                },
            };
            rasm_rhino_status status = HostNative.rasm_rhino_frame_image_read((void*)Interop.NativeNonConstPointer(pipeline), &image, *rows);
            GC.KeepAlive(this);
            return status;
        }, pipeline))
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, this)))
            .Bind(static read => read);
}
