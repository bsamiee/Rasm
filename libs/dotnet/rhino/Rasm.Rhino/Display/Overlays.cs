using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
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

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DisplayImage {

    // --- [CASES]

    public sealed record Svg(string Text) : DisplayImage;

    public sealed record Pixels(ReadOnlyMemory<byte> Data, Size Size, DisplayPixelFormat Format = DisplayPixelFormat.Bgra8, bool BottomUp = false) : DisplayImage;

    // --- [NATIVE]

    [SupportedOSPlatform("macos27.0")]
    internal unsafe IO<RasmRhinoHandle> Acquire() =>
        Native.Acquire(Switch<object>(svg: static _ => nameof(Svg), pixels: static pixels => (pixels.Size, pixels.Format, pixels.BottomUp)), Switch<Entry<RasmRhinoHandle>>(
            svg: static svg => (session, image) => {
                using StringWrapper text = new(svg.Text);
                return NativeMethods.rasm_rhino_display_svg_image_define(session, (void*)text.ConstPointer, image);
            },
            pixels: static pixels => (session, image) => {
                fixed (byte* bytes = pixels.Data.Span) {
                    RasmRhinoBitmap bitmap = new() {
                        pixels = bytes,
                        length = (nuint)pixels.Data.Length,
                        width = pixels.Size.Width,
                        height = pixels.Size.Height,
                        format = pixels.Format,
                        flags = pixels.BottomUp ? RasmRhinoBitmapFlagBits.BottomUp : default,
                    };
                    return NativeMethods.rasm_rhino_display_bitmap_image_define(session, bitmap, image);
                }
            }));
}

[SupportedOSPlatform("macos27.0")]
public sealed record Frame {

    // --- [STATE]

    internal RasmRhinoFrame Facts { get; private init; }

    public Option<ViewCaptureSettings> Print { get; private init; }

    public unsafe Option<IMTLCommandQueue> Queue => Optional(Runtime.GetINativeObject<IMTLCommandQueue>((nint)Facts.command_queue, owns: false));

    public unsafe Option<IMTLRenderCommandEncoder> Encoder => Optional(Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)Facts.render_encoder, owns: false));

    public Option<double> ThicknessScale => Facts.flags.HasFlag(RasmRhinoFrameFlagBits.ThickDisplayActive) ? Facts.thickness_scale : None;

    public bool Imprecise => Facts.flags.HasFlag(RasmRhinoFrameFlagBits.DisplayPrecisionErrorGreater);

    // --- [READING]

    public static unsafe IO<Frame> Read(DisplayPipeline pipeline, double tolerance) =>
        from facts in Native.Call<RasmRhinoFrame>(pipeline.Viewport.Id, (_, frame) => NativeMethods.rasm_rhino_display_frame_read((void*)Interop.NativeNonConstPointer(pipeline), tolerance, frame))
        from print in Products.Acquired(IO.lift(() => Optional(Interop.ViewCaptureFromPointer((nint)facts.print_info))))
        select new Frame { Facts = facts, Print = print };

    public static unsafe IO<(Memory2D<float> Depth, float Min, float Max)> ReadDepth(DisplayPipeline pipeline, Rectangle region) =>
        from valid in IO.lift(Fault.Unless(region is { Width: > 0, Height: > 0 } && (long)region.Width * region.Height <= System.Array.MaxLength, RhinoReason.OutOfRange, region))
        from read in IO.lift(() => {
            float[] buffer = GC.AllocateUninitializedArray<float>(region.Width * region.Height);
            float[] bounds = new float[2];
            return Native.Invoke<Unit>(pipeline.Viewport.Id, (_, _) => {
                fixed (float* pixels = buffer, extremes = bounds)
                    return NativeMethods.rasm_rhino_display_depth_read((void*)Interop.NativeNonConstPointer(pipeline), region, pixels, (nuint)buffer.Length, extremes, extremes + 1);
            }).Map(_ => (new Memory2D<float>(buffer, region.Height, region.Width), bounds[0], bounds[1]));
        })
        select read;

    // --- [PASSES]

    public void Describe(MTLRenderPipelineDescriptor descriptor) {
        RasmRhinoFrame facts = Facts;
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
    public static RenderState DepthClear => Framed(None, None, RasmRhinoFramePushFlagBits.ClearsDepth);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState BackBuffer => Framed(None, None, RasmRhinoFramePushFlagBits.SavesBackBuffer);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState ColorWriteDisabled => Framed(None, None, RasmRhinoFramePushFlagBits.DisablesColorWrite);

    [SupportedOSPlatform("macos27.0")]
    public static RenderState Attributes(Action<DisplayPipelineAttributes> edit) =>
        Framed(None, None, RasmRhinoFramePushFlagBits.SavesAttributes) switch {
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
    private static unsafe RenderState Framed(Option<ViewportInfo> projection, Option<Seq<Light>> lights, RasmRhinoFramePushFlagBits flags, [CallerMemberName] string member = "") =>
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
                        (RasmRhinoPriorFrame**)held);
                }).Map(static held => Some(held)), Option<nint>.None, member);
                try {
                    draw(pipeline);
                } finally {
                    pipeline.Flush();
                    prior.Iter(held => Overlays.Drawn(reported, Native.Invoke<Unit>(pipeline.Viewport.Id, (_, _) => NativeMethods.rasm_rhino_display_frame_pop((void*)Interop.NativeNonConstPointer(pipeline), (RasmRhinoPriorFrame*)held)), unit, member));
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
