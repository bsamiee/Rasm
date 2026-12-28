using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public bool InferredAttachments { get; }
    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats { get; }
    public MTLPixelFormat DepthFormat { get; }
    public MTLPixelFormat StencilFormat { get; }
    public nuint SampleCount { get; }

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
}

[SupportedOSPlatform("macos")]
public readonly ref struct MetalFrame {
    private readonly nint _print;

    public MetalFrameInfo Facts { get; }
    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    public IMTLRenderCommandEncoder Encoder { get; }

    private MetalFrame(MetalFrameInfo facts, IMTLDevice device, IMTLCommandQueue queue, IMTLRenderCommandEncoder encoder, nint print)
        => (Facts, Device, Queue, Encoder, _print) = (facts, device, queue, encoder, print);

    public Option<ViewCaptureSettings> CopyPrintSettings() => _print is 0 ? None : Optional(Interop.ViewCaptureFromPointer(_print));

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        descriptor.ColorAttachments[0].PixelFormat = Facts.ColorFormats.First;
        descriptor.ColorAttachments[1].PixelFormat = Facts.ColorFormats.Second;
        descriptor.ColorAttachments[1].WriteMask = MTLColorWriteMask.None;
        descriptor.DepthAttachmentPixelFormat = Facts.DepthFormat;
        descriptor.StencilAttachmentPixelFormat = Facts.StencilFormat;
        descriptor.RasterSampleCount = Facts.SampleCount;
    }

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
