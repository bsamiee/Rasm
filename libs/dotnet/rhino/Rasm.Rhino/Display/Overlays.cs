using System.Diagnostics;
using System.Drawing;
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

    // --- [IMAGES]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Overlay> Image(DisplayImage image, Func<DisplayPipeline, Rectangle> destination)
        => from handle in image.Acquire()
           from failures in IO.lift(static () => Ref(HashMap<Guid, Rectangle>()))
           select new Overlay(BoundingBox.Empty, pipeline => Session.Run(Fin<Unit> () => {
               Guid viewport = pipeline.Viewport.Id;
               Rectangle area = destination(pipeline);
               Option<Rectangle> current = Some(area);
               Option<Rectangle> previous = failures.Value.Find(viewport);
               return previous == current && image is DisplayImage.Svg
                   ? unit
                   : Native.Invoke<Unit>((viewport, area), (session, _) =>
                       NativeMethods.rasm_rhino_display_image_draw(session, (void*)Interop.NativeNonConstPointer(pipeline), handle, area)) switch {
                           Fin<Unit>.Fail when previous == current => unit,
                           Fin<Unit>.Succ drawn when previous.IsNone => drawn,
                           var drawn => failures.Exchange(rows => drawn switch {
                               Fin<Unit>.Fail => rows.AddOrUpdate(viewport, area),
                               _ when rows.Find(viewport) == previous => rows.Remove(viewport),
                               _ => rows,
                           }).RunSafe().Bind(prior => prior.Find(viewport) == current ? unit : drawn),
                       };
           }, unit));

    // --- [OVERLAYS]

    public static IO<Unit> Show(Atom<Seq<Overlay>> overlays, Func<Action<DrawEventArgs>, ConduitChannel> stage, ConduitBinding binding, RedrawPolicy redraw)
        => from enabled in Conduits.Enable(
            new ConduitDefinition(Seq(
                ConduitChannel.BoundingBox(_ => Conversions.Present(overlays.Value.Fold(BoundingBox.Empty, static (box, overlay) => BoundingBox.Union(box, overlay.Bounds)))),
                stage(args => overlays.Value.Iter(overlay => overlay.Draw(args.Display))))) { Binding = binding },
            redraw)
           from redrawn in Subscriptions.Changed(overlays).Attach(_ =>
               binding.Documents.Bind(docs => Products.Each(docs.Map(doc => Commits.WithinRedraw(doc, redraw, IO.pure(unit))))).Map(unit))
           select unit;

}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DisplayImage {

    // --- [CASES]

    public sealed record Svg(string Text) : DisplayImage;

    public sealed record Pixels(ReadOnlyMemory<byte> Data, Size Size, DisplayPixelFormat Format = DisplayPixelFormat.Bgra8, bool BottomUp = false) : DisplayImage;

    // --- [NATIVE]

    [SupportedOSPlatform("macos")]
    internal unsafe IO<rasm_rhino_handle> Acquire()
        => Native.Acquire(Switch<object>(svg: static _ => nameof(Svg), pixels: static pixels => (pixels.Size, pixels.Format, pixels.BottomUp)), Switch<Entry<rasm_rhino_handle>>(
            svg: static svg => (session, image) => {
                using StringWrapper text = new(svg.Text);
                rasm_rhino_image_definition definition = new() {
                    kind = rasm_rhino_image_kind.svg,
                    content = new() { svg = (void*)text.ConstPointer },
                };
                return NativeMethods.rasm_rhino_display_image_define(session, &definition, image);
            },
            pixels: static pixels => (session, image) => {
                fixed (byte* bytes = pixels.Data.Span)
                {
                    rasm_rhino_image_definition definition = new() {
                        kind = rasm_rhino_image_kind.bitmap,
                        content = new() {
                            bitmap = new rasm_rhino_bitmap {
                                pixels = bytes,
                                length = (nuint)pixels.Data.Length,
                                width = pixels.Size.Width,
                                height = pixels.Size.Height,
                                format = pixels.Format,
                                flags = pixels.BottomUp ? rasm_rhino_bitmap_flags.bottom_up : default,
                            },
                        },
                    };
                    return NativeMethods.rasm_rhino_display_image_define(session, &definition, image);
                }
            }));
}

[SupportedOSPlatform("macos")]
public sealed record Frame {

    // --- [STATE]

    internal rasm_rhino_frame Facts { get; private init; }

    public Option<ViewCaptureSettings> Print { get; private init; }

    public unsafe Option<IMTLCommandQueue> Queue => Optional(Runtime.GetINativeObject<IMTLCommandQueue>((nint)Facts.command_queue, owns: false));

    public unsafe Option<IMTLRenderCommandEncoder> Encoder => Optional(Runtime.GetINativeObject<IMTLRenderCommandEncoder>((nint)Facts.render_encoder, owns: false));

    public Option<double> ThicknessScale => Facts.flags.HasFlag(rasm_rhino_frame_flags.thick_display_active) ? Facts.thickness_scale : None;

    public bool Imprecise => Facts.flags.HasFlag(rasm_rhino_frame_flags.display_precision_error_greater);

    public bool RequiresCompleteDraw => Facts.flags.HasFlag(rasm_rhino_frame_flags.requires_complete_draw);

    // --- [READING]

    public static unsafe IO<Frame> Read(DisplayPipeline pipeline, double tolerance)
        => from facts in IO.lift(() => Native.Invoke<rasm_rhino_frame>(pipeline.Viewport.Id, (_, frame) => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_display_frame_read((void*)Interop.NativeNonConstPointer(pipeline), tolerance, frame);
            GC.KeepAlive(pipeline);
            return status;
        }))
           from print in Products.Acquired(IO.lift(() => Optional(Interop.ViewCaptureFromPointer((nint)facts.print_info))))
           select new Frame { Facts = facts, Print = print };

    public static IO<T> CaptureDepth<T>(RhinoView view, Size size, Func<(Bitmap Color, Memory2D<float> Depth, float Min, float Max), IO<T>> body, Option<Rectangle> region = default)
        => (from valid in IO.lift(Fault.Unless(size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, size))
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
        float[] buffer = GC.AllocateUninitializedArray<float>(area.Width * area.Height);
        float[] bounds = new float[2];
        return Native.Invoke<Unit>(viewport, (_, _) => {
            fixed (float* pixels = buffer, extremes = bounds)
                return NativeMethods.rasm_rhino_display_depth_read((void*)address, extent.Height, area, pixels, (nuint)buffer.Length, extremes, extremes + 1);
        }).Map(_ => (Depth: new Memory2D<float>(buffer, area.Height, area.Width), Min: bounds[0], Max: bounds[1]));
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

public abstract class RenderState {

    // --- [CASES]

    private RenderState() { }

    private sealed class Managed(Action<DisplayPipeline, Action<DisplayPipeline>> draw) : RenderState {
        public Action<DisplayPipeline, Action<DisplayPipeline>> Draw { get; } = draw;
    }

    private sealed class FrameState(
        Option<ViewportInfo> projected = default,
        Option<Seq<Light>> lighting = default,
        Seq<Action<DisplayPipelineAttributes>> edits = default,
        rasm_rhino_frame_push_flags options = default) : RenderState {

        private const rasm_rhino_frame_push_flags DepthFlags = rasm_rhino_frame_push_flags.clears_depth | rasm_rhino_frame_push_flags.clears_depth_in_place;

        private Option<ViewportInfo> Projected { get; } = projected;
        private Option<Seq<Light>> Lighting { get; } = lighting;
        private Seq<Action<DisplayPipelineAttributes>> Edits { get; } = edits;
        private rasm_rhino_frame_push_flags Options { get; } = options;

        public bool SavesDepthAfterClear(FrameState inner)
            => Options.HasFlag(rasm_rhino_frame_push_flags.clears_depth_in_place) && inner.Options.HasFlag(rasm_rhino_frame_push_flags.clears_depth);

        public FrameState Then(FrameState next) => new(
            next.Projected | Projected,
            next.Lighting | Lighting,
            Edits + next.Edits,
            ((Options | next.Options) & ~DepthFlags) | ((Options & DepthFlags) is not rasm_rhino_frame_push_flags.none ? Options & DepthFlags : next.Options & DepthFlags));

        [SupportedOSPlatform("macos")]
        public unsafe Action<DisplayPipeline> AroundFrame(Action<DisplayPipeline> draw) => pipeline => {
            pipeline.Flush();
            nint address = Interop.NativeNonConstPointer(pipeline);
            Guid viewport = pipeline.Viewport.Id;
            nint saved = Native.Invoke<nint>(viewport, (_, prior) => {
                using SimpleArrayGeometryPointer? lights = Lighting.Map(static list => new SimpleArrayGeometryPointer(list)).ValueUnsafe();
                rasm_rhino_status status = NativeMethods.rasm_rhino_display_frame_push(
                    (void*)address,
                    (void*)Projected.Map(static held => Interop.NativeNonConstPointer(held)).IfNone(nint.Zero),
                    (void*)(lights?.ConstPointer() ?? nint.Zero),
                    Options,
                    (rasm_rhino_prior_frame**)prior);
                GC.KeepAlive(Projected);
                return status;
            }).ThrowIfFail();
            try
            {
                Edits.Iter(edit => edit(pipeline.DisplayPipelineAttributes));
                draw(pipeline);
            } finally
            {
                try
                {
                    pipeline.Flush();
                } finally
                {
                    Session.Run(() => Native.Invoke<Unit>(viewport, (_, _) =>
                        NativeMethods.rasm_rhino_display_frame_pop((void*)address, (rasm_rhino_prior_frame*)saved)), unit, nameof(AroundFrame));
                }
            }
        };
    }

    // --- [STATES]

    public static RenderState Scoped(Action<DisplayPipeline, Action<DisplayPipeline>> draw) => new Managed(draw);

    public static RenderState DepthTest(bool enabled) => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting());

    public static RenderState DepthWrite(bool enabled) => Pushed(pipeline => pipeline.PushDepthWriting(enabled), static pipeline => pipeline.PopDepthWriting());

    public static RenderState Cull(CullFaceMode mode) => Pushed(pipeline => pipeline.PushCullFaceMode(mode), static pipeline => pipeline.PopCullFaceMode());

    public static RenderState Model(Transform xform) => Pushed(pipeline => pipeline.PushModelTransform(xform), static pipeline => pipeline.PopModelTransform());

    public static RenderState Projection2d { get; } = Pushed(static pipeline => pipeline.Push2dProjection(), static pipeline => pipeline.PopProjection());

    public static RenderState Depth(DepthMode mode) => Replaced(static pipeline => pipeline.DepthMode, static (pipeline, held) => pipeline.DepthMode = held, mode);

    public static RenderState Bias(ZBiasMode mode) => Replaced(static pipeline => pipeline.ZBiasMode, static (pipeline, held) => pipeline.ZBiasMode = held, mode);

    public static RenderState Clipped(Plane plane) => Pushed(pipeline =>
        (from valid in Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)
         let index = pipeline.AddClippingPlane(plane.Origin, plane.Normal)
         from accepted in Fault.Unless(index is >= 0, RhinoReason.Declined, plane)
         select index).ThrowIfFail(), static (pipeline, index) => pipeline.RemoveClippingPlane(index));

    [SupportedOSPlatform("macos")]
    public static RenderState Projection(ViewportInfo viewport) => new FrameState(projected: viewport);

    [SupportedOSPlatform("macos")]
    public static RenderState Lights(Seq<Light> lights) => new FrameState(lighting: lights);

    [SupportedOSPlatform("macos")]
    public static RenderState DepthClear { get; } = new FrameState(options: rasm_rhino_frame_push_flags.clears_depth);

    [SupportedOSPlatform("macos")]
    public static RenderState DepthClearInPlace { get; } = new FrameState(options: rasm_rhino_frame_push_flags.clears_depth_in_place);

    [SupportedOSPlatform("macos")]
    public static RenderState BackBuffer { get; } = new FrameState(options: rasm_rhino_frame_push_flags.saves_back_buffer);

    [SupportedOSPlatform("macos")]
    public static RenderState ColorWriteDisabled { get; } = new FrameState(options: rasm_rhino_frame_push_flags.disables_color_write);

    [SupportedOSPlatform("macos")]
    public static RenderState Attributes(Action<DisplayPipelineAttributes> edit)
        => new FrameState(edits: Seq(edit), options: rasm_rhino_frame_push_flags.saves_attributes);

    // --- [DRAWING]

    public Action<DisplayPipeline> Around(Action<DisplayPipeline> draw) => Around(Seq(this), draw);

    public static Action<DisplayPipeline> Around(Seq<RenderState> states, Action<DisplayPipeline> draw) {
        (Option<FrameState> Frame, Action<DisplayPipeline> Body) plan = states.FoldBack(
            (Frame: Option<FrameState>.None, Body: draw),
            static (next, state) => state switch {
                FrameState frame when next.Frame.Exists(frame.SavesDepthAfterClear) => (Some(frame), WithinFrame(next.Frame, next.Body)),
                FrameState frame => (Some(next.Frame.Match(Some: frame.Then, None: () => frame)), next.Body),
                Managed managed => (None, AroundManaged(managed, WithinFrame(next.Frame, next.Body))),
                _ => throw new UnreachableException(),
            });
        Action<DisplayPipeline> composed = WithinFrame(plan.Frame, plan.Body);
        return pipeline => Session.Run(Fin<Unit> () => {
            composed(pipeline);
            return unit;
        }, unit);
    }

    private static Action<DisplayPipeline> AroundManaged(Managed state, Action<DisplayPipeline> draw) => pipeline => state.Draw(pipeline, draw);

    private static Action<DisplayPipeline> WithinFrame(Option<FrameState> frame, Action<DisplayPipeline> draw)
        => frame.Match(
            Some: state => OperatingSystem.IsMacOSVersionAtLeast(27)
                ? state.AroundFrame(draw)
                : _ => Session.Failed(Fault.Of(RhinoReason.Unsupported, state)),
            None: () => draw);

    private static Managed Pushed<T>(Func<DisplayPipeline, T> push, Action<DisplayPipeline, T> pop)
        => new((pipeline, draw) => {
            T held = push(pipeline);
            try
            {
                draw(pipeline);
            } finally
            {
                pop(pipeline, held);
            }
        });

    private static Managed Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop) => Pushed(fun(push), (pipeline, _) => pop(pipeline));

    private static Managed Replaced<T>(Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value)
        => Pushed(pipeline => (Prior: read(pipeline), Written: fun(write)(pipeline, value)).Prior, write);
}
