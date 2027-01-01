using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Bindings;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct FrameScreenPort(int Left, int Right, int Bottom, int Top, int Near, int Far) {
    public Rectangle Bounds => Rectangle.FromLTRB(int.Min(Left, Right), int.Min(Top, Bottom), int.Max(Left, Right), int.Max(Top, Bottom));
    public static Transform RhinoToMetalClip => Transform.Identity with { M22 = -0.5d, M23 = 0.5d };

    public Point2d ToScreen(Point2d clip) => new(
        double.Lerp(Left, Right, (clip.X + 1d) * 0.5d),
        double.Lerp(Bottom, Top, (clip.Y + 1d) * 0.5d));

    public Point2d ToMetalClip(Point2d screen) => new(
        (screen.X - Left) * 2d / ((double)Right - Left) - 1d,
        (screen.Y - Bottom) * 2d / ((double)Top - Bottom) - 1d);

    internal static Option<FrameScreenPort> Read(rhino_frame_screen_port port)
        => Conversions.Present(port.left != port.right && port.top != port.bottom,
            new FrameScreenPort(port.left, port.right, port.bottom, port.top, port.near_depth, port.far_depth));
}

[SupportedOSPlatform("macos")]
public sealed class MetalFrameInfo {
    private readonly rhino_frame _frame;
    private readonly rhino_frame_pass _pass;

    public Seq<Point4d> ClippingPlanes { get; }

    internal unsafe MetalFrameInfo(rhino_frame frame, rhino_frame_pass pass, Seq<Point4d> planes)
        => (_frame, _pass, ClippingPlanes) = (frame with { device = null, command_queue = null, render_encoder = null }, pass, planes);

    public Guid Viewport => _pass.viewport;
    public Option<FrameScreenPort> ScreenPort => FrameScreenPort.Read(_pass.screen_port);
    public Rectangle ViewportPort => _pass.viewport_port;
    public System.Drawing.Point FramebufferOrigin => _pass.framebuffer_origin;
    public Size FramebufferSize => new(_pass.framebuffer_width, _pass.framebuffer_height);
    public double DpiScale => _pass.dpi_scale;
    public Option<Transform> WorldToClip => Conversions.Present(_pass.world_to_clip.IsValid, _pass.world_to_clip);
    public Size Pixels => new(_pass.frame_width, _pass.frame_height);
    public uint Channel => _pass.channel;
    public int RenderPass => _pass.render_pass;
    public int NestLevel => _pass.nest_level;
    public Option<double> ThicknessScale => Conversions.Present(_frame.flags.HasFlag(rhino_frame_flags.thick_display_active), _frame.thickness_scale);
    public bool Imprecise => _frame.flags.HasFlag(rhino_frame_flags.display_precision_error_greater);
    public bool RequiresCompleteDraw => _frame.flags.HasFlag(rhino_frame_flags.requires_complete_draw);
    public bool OverlayRedraw => _frame.flags.HasFlag(rhino_frame_flags.overlay_redraw);
    public bool Auxiliary => _frame.flags.HasFlag(rhino_frame_flags.auxiliary_pass);
    public bool Printing => _frame.flags.HasFlag(rhino_frame_flags.printing);
    public bool ViewCapture => _frame.flags.HasFlag(rhino_frame_flags.view_capture);
    public bool IsCapturing => _frame.IsCapturing;
    public uint Serial => _frame.serial;
    public uint StereoEye => _frame.stereo_eye;
    public uint FramesPerSecond => _frame.frames_per_second;
    public bool InferredAttachments => _pass.attachments is rhino_frame_attachment_source.inferred;
    public (MTLPixelFormat First, MTLPixelFormat Second) ColorFormats => ((MTLPixelFormat)_frame.color_pixel_formats[0], (MTLPixelFormat)_frame.color_pixel_formats[1]);
    public MTLPixelFormat DepthFormat => (MTLPixelFormat)_frame.depth_pixel_format;
    public MTLPixelFormat StencilFormat => (MTLPixelFormat)_frame.stencil_pixel_format;
    public nuint SampleCount => _frame.raster_sample_count;

    public Fin<ReadOnlyMemory<Vector4>> MetalClipping
        => ClippingPlanes.IsEmpty ? ReadOnlyMemory<Vector4>.Empty
            : from world in WorldToClip.ToFin(Fault.Of(RhinoReason.Missing, Viewport))
              from inverse in (FrameScreenPort.RhinoToMetalClip * world).TryGetInverse(out Transform found) ? Fin.Succ(found) : Fault.Of(RhinoReason.Invalid, Viewport)
              let clip = inverse.Transpose()
              from planes in Calls.Each(ClippingPlanes, (plane, index) => {
                  Point4d clipped = plane;
                  clipped.Transform(clip);
                  double scale = double.Abs(double.MaxMagnitude(double.MaxMagnitude(clipped.X, clipped.Y), double.MaxMagnitude(clipped.Z, clipped.W)));
                  return Fault.Unless(scale is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, plane, index)
                      .Map(_ => new Vector4((float)(clipped.X / scale), (float)(clipped.Y / scale), (float)(clipped.Z / scale), (float)(clipped.W / scale)));
              })
              select (ReadOnlyMemory<Vector4>)planes.ToArray();
}

[SupportedOSPlatform("macos")]
public readonly ref struct MetalFrame {
    public MetalFrameInfo Facts { get; }
    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    public IMTLRenderCommandEncoder Encoder { get; }

    private readonly Option<ViewCaptureSettings> _print;

    private MetalFrame(MetalFrameInfo facts, IMTLDevice device, IMTLCommandQueue queue, IMTLRenderCommandEncoder encoder, Option<ViewCaptureSettings> print)
        => (Facts, Device, Queue, Encoder, _print) = (facts, device, queue, encoder, print);

    public Option<ViewCaptureSettings> CopyPrintSettings() => _print.Map(static settings => new ViewCaptureSettings(settings));

    private static unsafe Fin<Option<ViewCaptureSettings>> Print(MetalFrameInfo facts)
        => facts.Printing
            ? Native.One<nint, ViewCaptureSettings>(facts.Serial, static row => Conversions.Required(Interop.ViewCaptureFromPointer(row)),
                    rows => NativeMethods.rhino_frame_print_read(facts.Serial, *rows)).Map(Some)
                .BindFail(static error => error.Only(RhinoReason.Missing) ? Option<ViewCaptureSettings>.None : error)
            : Option<ViewCaptureSettings>.None;

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        descriptor.ColorAttachments[0].PixelFormat = Facts.ColorFormats.First;
        descriptor.ColorAttachments[1].PixelFormat = Facts.ColorFormats.Second;
        descriptor.ColorAttachments[1].WriteMask = MTLColorWriteMask.None;
        descriptor.DepthAttachmentPixelFormat = Facts.DepthFormat;
        descriptor.StencilAttachmentPixelFormat = Facts.StencilFormat;
        descriptor.RasterSampleCount = Facts.SampleCount;
    }

    public static IO<MetalFrameInfo> Read(DisplayPipeline pipeline, double tolerance)
        => IO.lift(() => Read(pipeline, tolerance, draws: false).Map(static read => read.Facts)).OnMainThread;

    public static unsafe Fin<T> Draw<T>(DisplayPipeline pipeline, double tolerance, Func<MetalFrame, Fin<T>> draw)
        => Read(pipeline, tolerance, draws: true).Bind(read => Print(read.Facts).Bind(print => Try.lift(Fin<T> () => {
            using ViewCaptureSettings? snapshot = print.ValueUnsafe();
            return (Runtime.GetINativeObject<IMTLDevice>((nint)read.Frame.device, owns: false),
                Runtime.GetINativeObject<IMTLCommandQueue>((nint)read.Frame.command_queue, owns: false),
                Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)read.Frame.render_encoder, owns: false)) switch {
                    ( { } device, { } queue, { } encoder) => draw(new MetalFrame(read.Facts, device, queue, encoder, print)),
                    _ => Fault.Of(RhinoReason.Missing, read.Facts.Viewport),
                };
        }).Run()));

    private static unsafe Fin<(rhino_frame Frame, MetalFrameInfo Facts)> Read(DisplayPipeline pipeline, double tolerance, bool draws)
        => Native.Rows<(rhino_frame Frame, rhino_frame_pass Pass), rhino_frame_plane, Point4d>(pipeline, static plane => new Point4d(plane.x, plane.y, plane.z, plane.w),
            (read, planes) => NativeMethods.rhino_frame_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), tolerance, draws, &read->Frame, &read->Pass, planes), pipeline)
            .Map(static read => (read.Value.Frame, new MetalFrameInfo(read.Value.Frame, read.Value.Pass, read.Rows)));
}
