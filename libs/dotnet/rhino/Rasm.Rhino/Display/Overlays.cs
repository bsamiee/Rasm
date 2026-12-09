using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using ObjCRuntime;
using Rasm.Rhino.Document;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.Rhino.Display;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayPixelFormat {
    Rgba32f = 0,
    Rgba16f = 1,
    Rgba8 = 2,
    Bgra8 = 3,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Overlay(BoundingBox Bounds, Action<DisplayPipeline> Draw) {
    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<Overlay> Image(DisplayImage image, Func<DisplayPipeline, Rectangle> destination) =>
        from handle in image.Acquire()
        from reported in IO.lift(static () => Ref(value: false))
        select new Overlay(BoundingBox.Empty, pipeline => Overlays.Drawn(reported, Native.Invoke<Unit>(pipeline.Viewport.Id, (session, _) =>
            NativeMethods.rasm_rhino_display_image_draw(session, (void*)Interop.NativeNonConstPointer(pipeline), handle, destination(pipeline))), unit));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DisplayImage {

    // --- [CASES]

    public sealed record Svg(string Text) : DisplayImage;

    public sealed record Pixels(ReadOnlyMemory<byte> Data, Size Size, DisplayPixelFormat Format = DisplayPixelFormat.Bgra8, bool BottomUp = false) : DisplayImage;

    // --- [NATIVE]

    [SupportedOSPlatform("macos27.0")]
    internal unsafe IO<rasm_rhino_handle> Acquire() =>
        Native.Acquire(Switch<object>(svg: static _ => nameof(Svg), pixels: static pixels => (pixels.Size, pixels.Format, pixels.BottomUp)), Switch<Entry<rasm_rhino_handle>>(
            svg: static svg => (session, image) => {
                using StringWrapper text = new(svg.Text);
                return NativeMethods.rasm_rhino_display_svg_image_define(session, (void*)text.ConstPointer, image);
            },
            pixels: static pixels => (session, image) => {
                fixed (byte* bytes = pixels.Data.Span) {
                    rasm_rhino_bitmap bitmap = new() {
                        pixels = bytes,
                        length = (nuint)pixels.Data.Length,
                        width = pixels.Size.Width,
                        height = pixels.Size.Height,
                        format = pixels.Format,
                        flags = pixels.BottomUp ? rasm_rhino_bitmap_flags.bottom_up : default,
                    };
                    return NativeMethods.rasm_rhino_display_bitmap_image_define(session, bitmap, image);
                }
            }));
}

[SupportedOSPlatform("macos27.0")]
public sealed record Frame {

    // --- [STATE]

    internal rasm_rhino_frame Facts { get; private init; }

    public Option<ViewCaptureSettings> Print { get; private init; }

    public unsafe Option<IMTLCommandQueue> Queue => Optional(Runtime.GetINativeObject<IMTLCommandQueue>((nint)Facts.command_queue, owns: false));

    public unsafe Option<IMTLRenderCommandEncoder> Encoder => Optional(Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)Facts.render_encoder, owns: false));

    public Option<double> ThicknessScale => Facts.flags.HasFlag(rasm_rhino_frame_flags.thick_display_active) ? Facts.thickness_scale : None;

    public bool Imprecise => Facts.flags.HasFlag(rasm_rhino_frame_flags.display_precision_error_greater);

    // --- [READING]

    public static unsafe IO<Frame> Read(DisplayPipeline pipeline, double tolerance) =>
        from facts in Native.Call<rasm_rhino_frame>(pipeline.Viewport.Id, (_, frame) => NativeMethods.rasm_rhino_display_frame_read((void*)Interop.NativeNonConstPointer(pipeline), tolerance, frame))
        from print in Products.Acquired(IO.lift(() => Optional(Interop.ViewCaptureFromPointer((nint)facts.print_info))))
        select new Frame { Facts = facts, Print = print };

    public static IO<T> CaptureDepth<T>(RhinoView view, Size size, Func<(Bitmap Color, Memory2D<float> Depth, float Min, float Max), IO<T>> body, Option<Rectangle> region = default) =>
        (from valid in IO.lift(Fault.Unless(size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, size))
         from color in Products.Acquired(Products.Of(() => view.CaptureToBitmap(size, grid: false, worldAxes: false, cplaneAxes: false)))
         let extent = color.Size
         let area = region.IfNone(new Rectangle(System.Drawing.Point.Empty, extent))
         from fits in IO.lift(Fault.Unless(area is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 }
             && area.Width <= extent.Width - area.X && area.Height <= extent.Height - area.Y
             && (long)area.Width * area.Height <= System.Array.MaxLength, RhinoReason.OutOfRange, (extent, area)))
         from pipeline in IO.lift(Conversions.Required(view.DisplayPipeline, subject: view.ActiveViewportID))
         from address in IO.lift(() => Interop.NativeNonConstPointer(pipeline))
         from available in IO.lift(Fault.Unless(address != IntPtr.Zero, RhinoReason.Missing, view.ActiveViewportID))
         from samples in IO.lift(ReadDepth(view.ActiveViewportID, address, extent, area))
         from result in body((color, samples.Depth, samples.Min, samples.Max))
         select result).Bracket().OnUiThread();

    private static unsafe Fin<(Memory2D<float> Depth, float Min, float Max)> ReadDepth(Guid viewport, nint address, Size extent, Rectangle area) {
        Rectangle translated = new(area.X, extent.Height - area.Bottom, area.Width, area.Height);
        float[] buffer = GC.AllocateUninitializedArray<float>(area.Width * area.Height);
        float[] bounds = new float[2];
        return Native.Invoke<Unit>(viewport, (_, _) => {
            fixed (float* pixels = buffer, extremes = bounds)
                return NativeMethods.rasm_rhino_display_depth_read((void*)address, translated, pixels, (nuint)buffer.Length, extremes, extremes + 1);
        }).Map(_ => {
            Memory2D<float> depth = new(buffer, area.Height, area.Width);
            Span2D<float> rows = depth.Span;
            using SpanOwner<float> temporary = SpanOwner<float>.Allocate(area.Width);
            for (int row = 0; row < rows.Height / 2; row++) {
                Span<float> top = rows.GetRowSpan(row);
                Span<float> bottom = rows.GetRowSpan(rows.Height - row - 1);
                top.CopyTo(temporary.Span);
                bottom.CopyTo(top);
                temporary.Span.CopyTo(bottom);
            }
            return (Depth: depth, Min: bounds[0], Max: bounds[1]);
        });
    }

    // --- [PASSES]

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        rasm_rhino_frame facts = Facts;
        descriptor.ColorAttachments[0].PixelFormat = (MTLPixelFormat)facts.color_pixel_formats[0];
        descriptor.ColorAttachments[1].PixelFormat = (MTLPixelFormat)facts.color_pixel_formats[1];
        descriptor.DepthAttachmentPixelFormat = (MTLPixelFormat)facts.depth_stencil_pixel_format;
        descriptor.StencilAttachmentPixelFormat = (MTLPixelFormat)facts.depth_stencil_pixel_format;
        descriptor.RasterSampleCount = facts.raster_sample_count;
    }
}

public sealed record RenderState(Action<DisplayPipeline, Action<DisplayPipeline>> Draw) {

    // --- [STATES]

    public static RenderState DepthTest(bool enabled) => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting());

    public static RenderState DepthWrite(bool enabled) => Pushed(pipeline => pipeline.PushDepthWriting(enabled), static pipeline => pipeline.PopDepthWriting());

    public static RenderState Cull(CullFaceMode mode) => Pushed(pipeline => pipeline.PushCullFaceMode(mode), static pipeline => pipeline.PopCullFaceMode());

    public static RenderState Model(Transform xform) => Pushed(pipeline => pipeline.PushModelTransform(xform), static pipeline => pipeline.PopModelTransform());

    public static RenderState Projection2d { get; } = Pushed(static pipeline => pipeline.Push2dProjection(), static pipeline => pipeline.PopProjection());

    public static RenderState Depth(DepthMode mode) => Replaced(static pipeline => pipeline.DepthMode, static (pipeline, held) => pipeline.DepthMode = held, mode);

    public static RenderState Bias(ZBiasMode mode) => Replaced(static pipeline => pipeline.ZBiasMode, static (pipeline, held) => pipeline.ZBiasMode = held, mode);

    public static RenderState Clipped(Plane plane) => new((pipeline, draw) => {
        int index = pipeline.AddClippingPlane(plane.Origin, plane.Normal);
        try {
            draw(pipeline);
        } finally {
            pipeline.RemoveClippingPlane(index);
        }
    });

    [SupportedOSPlatform("macos27.0")]
    public static RenderState Projection(ViewportInfo viewport) => Framed(viewport, None, flags: default);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState Lights(Seq<Light> lights) => Framed(None, lights, flags: default);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState DepthClear => Framed(None, None, rasm_rhino_frame_push_flags.clears_depth);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState BackBuffer => Framed(None, None, rasm_rhino_frame_push_flags.saves_back_buffer);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState ColorWriteDisabled => Framed(None, None, rasm_rhino_frame_push_flags.disables_color_write);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState Attributes(Action<DisplayPipelineAttributes> edit) =>
        Framed(None, None, rasm_rhino_frame_push_flags.saves_attributes) switch {
            var saved => new((pipeline, draw) => saved.Draw(pipeline, framed => {
                edit(framed.DisplayPipelineAttributes);
                draw(framed);
            })),
        };

    // --- [DRAWING]

    public Action<DisplayPipeline> Around(Action<DisplayPipeline> draw) => pipeline => Draw(pipeline, draw);

    public static Action<DisplayPipeline> Around(Seq<RenderState> states, Action<DisplayPipeline> draw) =>
        states.FoldBack(draw, static (inner, state) => state.Around(inner));

    private static RenderState Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop) =>
        new((pipeline, draw) => {
            push(pipeline);
            try {
                draw(pipeline);
            } finally {
                pop(pipeline);
            }
        });

    private static RenderState Replaced<T>(Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value) =>
        new((pipeline, draw) => {
            T prior = read(pipeline);
            try {
                write(pipeline, value);
                draw(pipeline);
            } finally {
                write(pipeline, prior);
            }
        });

    [SupportedOSPlatform("macos27.0")]
    private static unsafe RenderState Framed(Option<ViewportInfo> projection, Option<Seq<Light>> lights, rasm_rhino_frame_push_flags flags, [CallerMemberName] string member = "") =>
        Ref(value: false) switch {
            var reported => new((pipeline, draw) => {
                pipeline.Flush();
                Option<nint> prior = Overlays.Drawn(reported, Native.Invoke<nint>(pipeline.Viewport.Id, (_, held) => {
                    using SimpleArrayGeometryPointer? listed = lights.Map(static list => new SimpleArrayGeometryPointer(list)).ValueUnsafe();
                    return NativeMethods.rasm_rhino_display_frame_push(
                        (void*)Interop.NativeNonConstPointer(pipeline),
                        (void*)projection.Map(static viewport => Interop.NativeNonConstPointer(viewport)).IfNone(nint.Zero),
                        (void*)(listed?.ConstPointer() ?? nint.Zero),
                        flags,
                        (rasm_rhino_prior_frame**)held);
                }).Map(static held => Some(held)), Option<nint>.None, member);
                try {
                    draw(pipeline);
                } finally {
                    pipeline.Flush();
                    prior.Iter(held => Overlays.Drawn(reported, Native.Invoke<Unit>(pipeline.Viewport.Id, (_, _) => NativeMethods.rasm_rhino_display_frame_pop((void*)Interop.NativeNonConstPointer(pipeline), (rasm_rhino_prior_frame*)held)), unit, member));
                }
            }),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Overlays {

    // --- [OVERLAYS]

    public static IO<Unit> Show(Atom<Seq<Overlay>> overlays, Func<Action<DrawEventArgs>, ConduitChannel> stage, ConduitBinding binding, RedrawPolicy redraw) =>
        from enabled in Conduits.Enable(
            new ConduitDefinition(Seq(
                ConduitChannel.BoundingBox(_ => Conversions.Present(overlays.Value.Fold(BoundingBox.Empty, static (box, overlay) => BoundingBox.Union(box, overlay.Bounds)))),
                stage(args => overlays.Value.Iter(overlay => overlay.Draw(args.Display))))) { Binding = binding },
            redraw)
        from redrawn in Subscriptions.Changed(overlays).Attach(_ =>
            binding.Documents.Bind(docs => Products.Each(docs.Map(doc => Commits.WithinRedraw(doc, redraw, IO.pure(unit))))).Map(unit))
        select unit;

    // --- [DRAWING]

    internal static T Drawn<T>(LanguageExt.Ref<bool> reported, Fin<T> step, T skipped, [CallerMemberName] string member = "") =>
        step.IfFail(error => Session.Run(reported.Exchange(static _ => true).Bind(prior => prior ? IO.pure(skipped) : IO.fail<T>(error)), skipped, member));
}
