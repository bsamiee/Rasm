using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public readonly ref struct PixelView {
    internal PixelView(PixelExtent extent, int stride, DisplayPixelFormat format, ReadOnlySpan<byte> bytes, bool bottomUp = false, System.Drawing.Point origin = default) {
        Extent = extent;
        Origin = origin;
        Stride = stride;
        Format = format;
        Bytes = bytes;
        BottomUp = bottomUp;
    }

    public PixelExtent Extent { get; }
    public Size Size => new(Extent.Width, Extent.Height);
    public System.Drawing.Point Origin { get; }
    public Rectangle Region => new(Origin, Size);
    public int Stride { get; }
    public bool BottomUp { get; }
    public DisplayPixelFormat Format { get; }
    public ReadOnlySpan<byte> Bytes { get; }

    public ReadOnlySpan<byte> Row(int index)
        => index >= 0 && index < Extent.Height
            ? Bytes.Slice((BottomUp ? Extent.Height - 1 - index : index) * Stride, Extent.Width * Format.Bytes)
            : throw new ArgumentOutOfRangeException(nameof(index));

    [SupportedOSPlatform("macos")]
    public Fin<TextureLease> Upload(TexturePool textures)
        => textures.Leased(new TextureShape(Extent, Format.Map(
            rgba32f: MTLPixelFormat.RGBA32Float, rgba16f: MTLPixelFormat.RGBA16Float,
            rgba8: MTLPixelFormat.RGBA8Unorm, bgra8: MTLPixelFormat.BGRA8Unorm), MTLTextureUsage.ShaderRead), Bytes, BottomUp ? -Stride : Stride);

    public DisplayImage.Pixels Copy()
        => new(Bytes.ToArray(), Size) { Format = Format, RowBytes = Stride, BottomUp = BottomUp };

    public unsafe Fin<Bitmap> ToBitmap() {
        fixed (byte* data = Bytes)
            return Convert((nint)data, Size, Stride, Format.Layout, BottomUp);

        static Fin<Bitmap> Convert(nint data, Size size, int stride, SKColorType layout, bool bottomUp)
            => Try.lift(() => new Bitmap(size.Width, size.Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb)).Run()
                .Bind(bitmap => Try.lift(Fin<Bitmap> () => {
                    BitmapData locked = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
                    try {
                        SKImageInfo info = new(size.Width, size.Height, layout, SKAlphaType.Unpremul);
                        using SKPixmap source = new(info, data, stride);
                        int step = bottomUp ? -locked.Stride : locked.Stride;
                        nint start = locked.Scan0 + (bottomUp ? (nint)(size.Height - 1) * locked.Stride : 0);
                        SKImageInfo block = new(size.Width, step > 0 ? size.Height : 1, SKColorType.Bgra8888, SKAlphaType.Unpremul);
                        for (int y = 0; y < size.Height; y += block.Height) {
                            nint destination = start + (nint)y * step;
                            if (!source.ReadPixels(block, destination, int.Abs(step), 0, y))
                                return Fault.Of(RhinoReason.Declined, info, y);
                        }
                        return bitmap;
                    } finally {
                        bitmap.UnlockBits(locked);
                    }
                }).Run().MapFail(error => {
                    bitmap.Dispose();
                    return error;
                }));
    }

    internal static unsafe Fin<T> Read<T>(rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet((uint)pixels.format, out DisplayPixelFormat? format) && pixels.pixel_size == format.Bytes
            ? format.Storage(pixels.region.Size, pixels.stride, pixels.length).Bind(storage => pixels.data is null
                ? Fault.Of(RhinoReason.Missing, pixels.region)
                : Try.lift(() => read(new PixelView(storage.Extent, storage.Stride, format,
                    new ReadOnlySpan<byte>(pixels.data, (int)pixels.length), pixels.bottom_up, pixels.region.Location))).Run())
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

public closed record FrameMask {
    public sealed record WiresAlpha(Color Mask, Color Background, int Scale = 1) : FrameMask;
    public sealed record ObjectsAlpha(Color Mask, Color Background) : FrameMask;
    public sealed record Wires(Color Background, int Scale = 1) : FrameMask;
    public sealed record Specular(bool IgnoresTransparency = false) : FrameMask;

    internal rhino_frame_mask NativeRequest => this switch {
        WiresAlpha alpha => new() {
            kind = rhino_frame_image_kind.wires_alpha, scale = alpha.Scale, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
        },
        ObjectsAlpha alpha => new() {
            kind = rhino_frame_image_kind.objects_alpha, scale = 1, mask = Native.Argb(alpha.Mask), background = Native.Argb(alpha.Background),
        },
        Wires wires => new() { kind = rhino_frame_image_kind.wires, scale = wires.Scale, background = Native.Argb(wires.Background) },
        Specular specular => new() { kind = rhino_frame_image_kind.specular, scale = 1, ignores_transparency = specular.IgnoresTransparency },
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
            Masked mask => (mask.Mode, Requested(mask.Size, mask.Content)),
        };
        return Native.Sent(mode, id => Native.Rows<rhino_pixels, Fin<T>>(this, pixels => PixelView.Read(pixels, read), rows => {
            rhino_frame_image image = request;
            image.mode = id;
            return HostNative.rhino_frame_image_read((void*)Interop.NativeNonConstPointer(pipeline), &image, *rows);
        }, pipeline)).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, this))).Bind(static result => result);
    }

    private static rhino_frame_image Requested(Size size, FrameMask content) {
        rhino_frame_mask mask = content.NativeRequest;
        return new() {
            kind = mask.kind, width = size.Width, height = size.Height, scale = mask.scale,
            mask = mask.mask, background = mask.background, ignores_transparency = mask.ignores_transparency,
        };
    }
}
