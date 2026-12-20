using System.Drawing;
using System.Drawing.Imaging;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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

    public Fin<Bitmap> ToBitmap() {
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

public readonly record struct FrameScreenPort(int Left, int Right, int Bottom, int Top, int Near, int Far) {
    public Rectangle Bounds => Rectangle.FromLTRB(int.Min(Left, Right), int.Min(Top, Bottom), int.Max(Left, Right), int.Max(Top, Bottom));

    public Point2d ToScreen(Point2d clip) => new(
        double.Lerp(Left, Right, (clip.X + 1d) * 0.5d),
        double.Lerp(Bottom, Top, (clip.Y + 1d) * 0.5d));

    public Point2d ToMetalClip(Point2d screen) => new(
        (screen.X - Left) * 2d / ((double)Right - Left) - 1d,
        (screen.Y - Bottom) * 2d / ((double)Top - Bottom) - 1d);

    public static Transform RhinoToMetalClip => Transform.Identity with { M22 = -0.5d, M23 = 0.5d };

    internal static Option<FrameScreenPort> Read(rhino_frame_screen_port port)
        => Conversions.Present(port.left != port.right && port.top != port.bottom,
            new FrameScreenPort(port.left, port.right, port.bottom, port.top, port.near_depth, port.far_depth));
}

[SupportedOSPlatform("macos")]
public sealed class MetalFrameInfo {

    private readonly rhino_frame_flags _flags;

    internal MetalFrameInfo(rhino_frame facts, rhino_frame_pass pass) {
        _flags = facts.flags;
        Viewport = pass.viewport;
        ScreenPort = FrameScreenPort.Read(pass.screen_port);
        ViewportPort = pass.viewport_port;
        FramebufferOrigin = pass.framebuffer_origin;
        FramebufferSize = new Size(pass.framebuffer_width, pass.framebuffer_height);
        DpiScale = pass.dpi_scale;
        WorldToClip = Conversions.Present(pass.world_to_clip.IsValid, pass.world_to_clip);
        ClippingPlanes = pass.clip_plane_count == 0 ? ReadOnlyMemory<Point4d>.Empty : CopiedPlanes(pass);
        MetalClipping = ClippingPlanes.IsEmpty ? ReadOnlyMemory<Vector4>.Empty
            : WorldToClip.ToFin(Fault.Of(RhinoReason.Missing, Viewport)).Bind(world => ToMetalPlanes(FrameScreenPort.RhinoToMetalClip * world));
        Pixels = new Size(pass.frame_width, pass.frame_height);
        Channel = pass.channel;
        RenderPass = pass.render_pass;
        NestLevel = pass.nest_level;
        InferredAttachments = pass.attachments is rhino_frame_attachment_source.inferred;
        ThicknessScale = Conversions.Present(_flags.HasFlag(rhino_frame_flags.thick_display_active), facts.thickness_scale);
        Serial = facts.serial;
        StereoEye = facts.stereo_eye;
        FramesPerSecond = facts.frames_per_second;
        ColorFormats = ((MTLPixelFormat)facts.color_pixel_formats[0], (MTLPixelFormat)facts.color_pixel_formats[1]);
        DepthFormat = (MTLPixelFormat)facts.depth_pixel_format;
        StencilFormat = (MTLPixelFormat)facts.stencil_pixel_format;
        SampleCount = facts.raster_sample_count;
    }

    // --- [FACTS]

    public Guid Viewport { get; }
    public Option<FrameScreenPort> ScreenPort { get; }
    public Rectangle ViewportPort { get; }
    public System.Drawing.Point FramebufferOrigin { get; }
    public Size FramebufferSize { get; }
    public double DpiScale { get; }
    public Option<Transform> WorldToClip { get; }
    public ReadOnlyMemory<Point4d> ClippingPlanes { get; }
    public Fin<ReadOnlyMemory<Vector4>> MetalClipping { get; }
    public Size Pixels { get; }
    public uint Channel { get; }
    public int RenderPass { get; }
    public int NestLevel { get; }
    public Option<double> ThicknessScale { get; }
    public bool Imprecise => _flags.HasFlag(rhino_frame_flags.display_precision_error_greater);
    public bool RequiresCompleteDraw => _flags.HasFlag(rhino_frame_flags.requires_complete_draw);
    public bool OverlayRedraw => _flags.HasFlag(rhino_frame_flags.overlay_redraw);
    public bool Auxiliary => _flags.HasFlag(rhino_frame_flags.auxiliary_pass);
    public bool Printing => _flags.HasFlag(rhino_frame_flags.printing);
    public bool ViewCapture => _flags.HasFlag(rhino_frame_flags.view_capture);
    public uint Serial { get; }
    public uint StereoEye { get; }
    public uint FramesPerSecond { get; }

    // --- [PASSES]

    private static unsafe ReadOnlyMemory<Point4d> CopiedPlanes(rhino_frame_pass pass) {
        ReadOnlySpan<rhino_frame_plane> native = new(pass.clip_planes, checked((int)pass.clip_plane_count));
        Point4d[] planes = new Point4d[native.Length];
        for (int index = 0; index < native.Length; index++) {
            rhino_frame_plane plane = native[index];
            planes[index] = new Point4d(plane.x, plane.y, plane.z, plane.w);
        }

        return planes;
    }

    private Fin<ReadOnlyMemory<Vector4>> ToMetalPlanes(Transform worldToMetal) {
        if (!worldToMetal.TryGetInverse(out Transform inverse))
            return Fault.Of(RhinoReason.Invalid, Viewport);
        Transform transpose = inverse.Transpose();
        Vector4[] planes = new Vector4[ClippingPlanes.Length];
        for (int index = 0; index < planes.Length; index++) {
            Point4d plane = ClippingPlanes.Span[index];
            plane.Transform(transpose);
            double scale = double.Max(double.Max(double.Abs(plane.X), double.Abs(plane.Y)), double.Max(double.Abs(plane.Z), double.Abs(plane.W)));
            if (!(scale > 0d && double.IsFinite(scale)))
                return Fault.Of(RhinoReason.Invalid, plane, index);
            planes[index] = new Vector4((float)(plane.X / scale), (float)(plane.Y / scale), (float)(plane.Z / scale), (float)(plane.W / scale));
        }

        return Fin.Succ<ReadOnlyMemory<Vector4>>(planes);
    }

    public bool InferredAttachments { get; }
    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats { get; }
    public MTLPixelFormat DepthFormat { get; }
    public MTLPixelFormat StencilFormat { get; }
    public nuint SampleCount { get; }
}

[SupportedOSPlatform("macos")]
public readonly ref struct MetalFrame {
    private readonly nint _print;

    private MetalFrame(MetalFrameInfo facts, IMTLDevice device, IMTLCommandQueue queue, IMTLRenderCommandEncoder encoder, nint print)
        => (Facts, Device, Queue, Encoder, _print) = (facts, device, queue, encoder, print);

    public MetalFrameInfo Facts { get; }
    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    public IMTLRenderCommandEncoder Encoder { get; }

    public Option<ViewCaptureSettings> CopyPrintSettings() => _print is 0 ? None : Optional(Interop.ViewCaptureFromPointer(_print));

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        descriptor.ColorAttachments[0].PixelFormat = Facts.ColorFormats.First;
        descriptor.ColorAttachments[1].PixelFormat = Facts.ColorFormats.Second;
        descriptor.ColorAttachments[1].WriteMask = MTLColorWriteMask.None;
        descriptor.DepthAttachmentPixelFormat = Facts.DepthFormat;
        descriptor.StencilAttachmentPixelFormat = Facts.StencilFormat;
        descriptor.RasterSampleCount = Facts.SampleCount;
    }

    // --- [READING]

    public static unsafe IO<MetalFrameInfo> Read(DisplayPipeline pipeline, double tolerance)
        => IO.lift(() => Native.Value<(rhino_frame Facts, rhino_frame_pass Pass)>(pipeline,
                read => HostNative.rhino_frame_inspect((void*)Interop.NativeNonConstPointer(pipeline), tolerance, &read->Facts, &read->Pass), pipeline)
            .Map(static read => new MetalFrameInfo(read.Facts, read.Pass))).OnMainThread;

    public static unsafe Fin<T> Draw<T>(DrawEventArgs args, double tolerance, Func<MetalFrame, Fin<T>> draw) {
        Option<Fin<T>> result = None;
        using GCHandle<object> context = new(new Action<rhino_frame, rhino_frame_pass>((facts, pass) =>
            result = Some(Try.lift(Fin<T> () => (Runtime.GetINativeObject<IMTLDevice>((nint)facts.device, owns: false),
                Runtime.GetINativeObject<IMTLCommandQueue>((nint)facts.command_queue, owns: false),
                Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)facts.render_encoder, owns: false)) switch {
                    ( { } device, { } queue, { } encoder) => draw(new MetalFrame(new MetalFrameInfo(facts, pass), device, queue, encoder, (nint)facts.print_info)),
                    _ => Fault.Of(RhinoReason.Missing, pass.viewport),
                }).Run())));
        DisplayPipeline pipeline = args.Display;
        return Native.Value<Unit>(pipeline, _ => HostNative.rhino_frame_draw((void*)Interop.NativeNonConstPointer(pipeline), tolerance, new rhino_frame_drawer {
            context = (void*)GCHandle<object>.ToIntPtr(context), on = &Drawing,
        }), pipeline, args).Bind(_ => result.IfNone(() => Fault.Of(RhinoReason.Missing, pipeline)));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Drawing(void* context, rhino_frame* facts, rhino_frame_pass* pass)
        => Native.Dispatch<Action<rhino_frame, rhino_frame_pass>>(context, draw => {
            draw(*facts, *pass);
            return rhino_status.done;
        });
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
