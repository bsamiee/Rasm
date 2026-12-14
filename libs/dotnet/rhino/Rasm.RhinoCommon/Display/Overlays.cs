using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Document;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Display;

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
    public static IO<Overlay> Image(DisplayImage image, Func<DisplayPipeline, Rectangle> destination)
        => from handle in image.Acquire()
           from refused in atomIO(HashMap<Guid, Rectangle>())
           select new Overlay(BoundingBox.Empty, pipeline => Session.Run(Fin<Unit> () => {
               (Guid viewport, Rectangle area) = (pipeline.Viewport.Id, destination(pipeline));
               bool repeated = refused.Value.Find(viewport) == Some(area);
               return repeated && image is DisplayImage.Svg
                   ? unit
                   : Drawn(pipeline, handle, viewport, area) switch {
                       Fin<Unit>.Succ => refused.Value.ContainsKey(viewport) ? ignore(refused.Swap(held => held.Remove(viewport))) : unit,
                       Fin<Unit>.Fail when repeated => unit,
                       var failed => failed.MapFail(error => {
                           _ = refused.Swap(held => held.AddOrUpdate(viewport, area));
                           return error;
                       }),
                   };
           }, unit));

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> Drawn(DisplayPipeline pipeline, rasm_rhino_handle image, Guid viewport, Rectangle area)
        => Native.Invoke<Unit>((viewport, area), (session, _) => NativeMethods.rasm_rhino_display_image_draw(session, (void*)Interop.NativeNonConstPointer(pipeline), image, area));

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
                fixed (byte* bytes = pixels.Data.Span) {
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
        return Native.Invoke<(float Min, float Max)>(viewport, (_, extremes) => {
            fixed (float* pixels = buffer)
                return NativeMethods.rasm_rhino_display_depth_read((void*)address, extent.Height, area, pixels, (nuint)buffer.Length, &extremes->Min, &extremes->Max);
        }).Map(extremes => (Depth: new Memory2D<float>(buffer, area.Height, area.Width), extremes.Min, extremes.Max));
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

public sealed class RenderState {

    // --- [STATE]

    private readonly Either<FrameState, Func<Action<DisplayPipeline>, Action<DisplayPipeline>>> _kind;

    private RenderState(Either<FrameState, Func<Action<DisplayPipeline>, Action<DisplayPipeline>>> kind) => _kind = kind;

    private sealed record FrameState {
        private const rasm_rhino_frame_push_flags DepthFlags = rasm_rhino_frame_push_flags.clears_depth | rasm_rhino_frame_push_flags.clears_depth_in_place;

        public Option<ViewportInfo> Projected { get; init; }
        public Option<Seq<Light>> Lighting { get; init; }
        public Seq<Action<DisplayPipelineAttributes>> Edits { get; init; }
        public rasm_rhino_frame_push_flags Options { get; init; }

        public FrameState Then(FrameState next) => new() {
            Projected = next.Projected | Projected,
            Lighting = next.Lighting | Lighting,
            Edits = (Edits + next.Edits).Strict(),
            Options = ((Options | next.Options) & ~DepthFlags) | ((Options & DepthFlags) is not rasm_rhino_frame_push_flags.none ? Options & DepthFlags : next.Options & DepthFlags),
        };

        [SupportedOSPlatform("macos")]
        public unsafe Action<DisplayPipeline> AroundFrame(Action<DisplayPipeline> draw) {
            ViewportInfo? projected = Projected.ValueUnsafe();
            return pipeline => {
                pipeline.Flush();
                nint address = Interop.NativeNonConstPointer(pipeline);
                Guid viewport = pipeline.Viewport.Id;
                nint saved = Native.Invoke<nint>(viewport, (_, prior) => {
                    using SimpleArrayGeometryPointer? lights = Lighting.Map(static list => new SimpleArrayGeometryPointer(list)).ValueUnsafe();
                    rasm_rhino_status status = NativeMethods.rasm_rhino_display_frame_push(
                        (void*)address,
                        (void*)(projected is null ? nint.Zero : Interop.NativeNonConstPointer(projected)),
                        (void*)(lights?.ConstPointer() ?? nint.Zero),
                        Options,
                        (rasm_rhino_prior_frame**)prior);
                    GC.KeepAlive(projected);
                    return status;
                }).ThrowIfFail();
                try {
                    Edits.Iter(edit => edit(pipeline.DisplayPipelineAttributes));
                    draw(pipeline);
                } finally {
                    try {
                        pipeline.Flush();
                    } finally {
                        Session.Run(() => Native.Invoke<Unit>(viewport, (_, _) =>
                            NativeMethods.rasm_rhino_display_frame_pop((void*)address, (rasm_rhino_prior_frame*)saved)), unit, nameof(AroundFrame));
                    }
                }
            };
        }
    }

    // --- [STATES]

    public static RenderState Scoped(Action<DisplayPipeline, Action<DisplayPipeline>> draw)
        => new(Right<FrameState, Func<Action<DisplayPipeline>, Action<DisplayPipeline>>>(body => pipeline => draw(pipeline, body)));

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
    public static RenderState Projection(ViewportInfo viewport) => new(new FrameState { Projected = viewport });

    [SupportedOSPlatform("macos")]
    public static RenderState Lights(Seq<Light> lights) => new(new FrameState { Lighting = lights });

    [SupportedOSPlatform("macos")]
    public static RenderState DepthClear { get; } = new(new FrameState { Options = rasm_rhino_frame_push_flags.clears_depth });

    [SupportedOSPlatform("macos")]
    public static RenderState DepthClearInPlace { get; } = new(new FrameState { Options = rasm_rhino_frame_push_flags.clears_depth_in_place });

    [SupportedOSPlatform("macos")]
    public static RenderState BackBuffer { get; } = new(new FrameState { Options = rasm_rhino_frame_push_flags.saves_back_buffer });

    [SupportedOSPlatform("macos")]
    public static RenderState ColorWriteDisabled { get; } = new(new FrameState { Options = rasm_rhino_frame_push_flags.disables_color_write });

    [SupportedOSPlatform("macos")]
    public static RenderState Attributes(Action<DisplayPipelineAttributes> edit)
        => new(new FrameState { Edits = Seq(edit), Options = rasm_rhino_frame_push_flags.saves_attributes });

    // --- [DRAWING]

    public Action<DisplayPipeline> Around(Action<DisplayPipeline> draw) => Around(Seq(this), draw);

    public static Action<DisplayPipeline> Around(Seq<RenderState> states, Action<DisplayPipeline> draw) {
        (Option<FrameState> Frame, Action<DisplayPipeline> Body) plan = states.FoldBack(
            (Frame: Option<FrameState>.None, Body: draw),
            static (next, state) => state._kind.Match<(Option<FrameState>, Action<DisplayPipeline>)>(
                Left: frame => frame.Options.HasFlag(rasm_rhino_frame_push_flags.clears_depth_in_place)
                    && next.Frame.Exists(static inner => inner.Options.HasFlag(rasm_rhino_frame_push_flags.clears_depth))
                    ? (Some(frame), WithinFrame(next.Frame, next.Body))
                    : (Some(next.Frame.Match(Some: frame.Then, None: () => frame)), next.Body),
                Right: around => (None, around(WithinFrame(next.Frame, next.Body)))));
        Action<DisplayPipeline> composed = WithinFrame(plan.Frame, plan.Body);
        return pipeline => Session.Run(Fin<Unit> () => {
            composed(pipeline);
            return unit;
        }, unit);
    }

    private static Action<DisplayPipeline> WithinFrame(Option<FrameState> frame, Action<DisplayPipeline> draw)
        => frame.Match(
            Some: state => OperatingSystem.IsMacOSVersionAtLeast(27)
                ? state.AroundFrame(draw)
                : _ => Session.Failed(Fault.Of(RhinoReason.Unsupported, state)),
            None: () => draw);

    private static RenderState Pushed<T>(Func<DisplayPipeline, T> push, Action<DisplayPipeline, T> pop)
        => Scoped((pipeline, draw) => {
            T held = push(pipeline);
            try {
                draw(pipeline);
            } finally {
                pop(pipeline, held);
            }
        });

    private static RenderState Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop)
        => Scoped((pipeline, draw) => {
            push(pipeline);
            try {
                draw(pipeline);
            } finally {
                pop(pipeline);
            }
        });

    private static RenderState Replaced<T>(Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value)
        => Pushed(pipeline => {
            T prior = read(pipeline);
            write(pipeline, value);
            return prior;
        }, write);
}
