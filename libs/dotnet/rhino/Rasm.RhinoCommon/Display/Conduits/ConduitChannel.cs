using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using SuperLinq;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FrameStage {
    public static readonly FrameStage BeforeObjects = new();
    public static readonly FrameStage BeforeTransparentObjects = new();
    public static readonly FrameStage AfterObjects = new();
    public static readonly FrameStage Foreground = new();
    public static readonly FrameStage Overlay = new();

    internal static bool Completes(DisplayPipeline pipeline) => pipeline.IsPrinting || pipeline.IsInViewCapture;
}

public readonly ref struct FrameStartContext {
    private readonly Span<rhino_frame_fill> _fill;

    internal unsafe FrameStartContext(rhino_frame_start frame) {
        _fill = new Span<rhino_frame_fill>(frame.fill, 1);
        Viewport = frame.viewport;
        Document = frame.document;
        Space = frame.page_space ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace;
    }

    public Guid Viewport { get; }
    public uint Document { get; }
    public ActiveSpace Space { get; }

    public void SetFill(Color color) => SetFill(color, color, color, color);

    public void SetFill(Color top, Color bottom) => SetFill(top, bottom, top, bottom);

    public void SetFill(Color topLeft, Color bottomLeft, Color topRight, Color bottomRight)
        => _fill[0] = new rhino_frame_fill {
            top_left = Native.Argb(topLeft),
            bottom_left = Native.Argb(bottomLeft),
            top_right = Native.Argb(topRight),
            bottom_right = Native.Argb(bottomRight),
            set = true,
        };
}

public closed record ConduitChannel {
    public sealed record Bounds(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> Box, bool ZoomExtents = false) : ConduitChannel;
    public sealed record Culling(Func<CullObjectEventArgs, bool> Culled) : ConduitChannel;
    public sealed record FrameStart(Action<FrameStartContext> Draw) : ConduitChannel;
    public sealed record BeforeObject(Func<DrawObjectEventArgs, bool> Draws) : ConduitChannel;
    public sealed record AfterObject(Action<DrawObjectEventArgs> Draw) : ConduitChannel;
    public sealed record Drawn(FrameStage Stage, Action<DrawEventArgs> Draw) : ConduitChannel {
        public bool IncludeInCapture { get; init; } = true;
    }
    public sealed record Figures(Atom<Seq<Figure>> Shown, FrameStage Stage) : ConduitChannel {
        public bool ZoomExtents { get; init; }
        public bool IncludeInCapture { get; init; } = true;
    }
    public sealed record Pixels(Action<RhinoViewport, PixelView> Read, bool Alpha = false, bool BottomUp = false) : ConduitChannel;
    public sealed record Widget(ShownWidget Shown) : ConduitChannel;

    // --- [REGISTRATION]

    internal static IO<(Seq<DisplayConduit> Managed, Seq<rhino_handle> Lists)> Compile(ViewConduit conduit, Func<Guid, uint, ActiveSpace, bool> contains, IO<Unit> redraw) {
        bool unselected = conduit.Scope.Selection is SelectionFilter.Unselected;

        bool Shows(DrawEventArgs args) => conduit.Binding is ConduitBinding.Everywhere && conduit.Space is ActiveSpace.None
            || contains(args.Viewport.Id, args.RhinoDoc?.RuntimeSerialNumber ?? args.Viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
                args.Viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace);

        return from plan in conduit.Channels.FoldM(new Plan(), (prior, channel) => channel switch {
            Bounds bounds => IO.pure(prior.Include(bounds.Box, bounds.ZoomExtents)),
            Culling cull => IO.pure(prior with {
                Cull = prior.Cull + (args => args.CullObject = args.CullObject || (!unselected || conduit.Scope.MatchesSelection(args.RhinoObject)) && cull.Culled(args)),
            }),
            BeforeObject before => IO.pure(prior with {
                Before = prior.Before + (args => args.DrawObject = args.DrawObject && (unselected && !conduit.Scope.MatchesSelection(args.RhinoObject) || before.Draws(args))),
            }),
            AfterObject after => IO.pure(prior with { After = prior.After + after.Draw }),
            FrameStart start => IO.pure(prior with { Start = prior.Start + start.Draw }),
            Drawn drawn => IO.pure(prior.At(drawn.Stage, drawn.Draw, drawn.IncludeInCapture)),
            Figures figures => Figure.Drawn(figures.Shown, redraw).Map(scene =>
                prior.Scene(figures.Stage, scene.Bounds, scene.Draw, conduit.Extents || figures.ZoomExtents, figures.IncludeInCapture)),
            Pixels pixels => IO.pure(prior with { Readers = prior.Readers.Add(pixels) }),
            Widget { Shown.Handle: { pool: not 0 } list } when conduit.Binding is not ConduitBinding.Bound { Exclusive: true } || conduit.Channels.Count is 1
                => IO.pure(prior with { Lists = prior.Lists.Add(list) }),
            Widget widget => IO.pure(prior.Scene(FrameStage.AfterObjects,
                () => Session.Run(widget.Shown.Bounds).IfFail(BoundingBox.Empty), pipeline => ignore(Session.Run(widget.Shown.Draw(pipeline))), conduit.Extents, capture: true)),
        })
               from start in plan.Start is null ? unitIO : Beginning(frame => {
                   if (contains(frame.Viewport, frame.Document, frame.Space))
                       Run(plan.Start, frame, nameof(FrameStart));
               })
               from transparent in plan.Transparent is null ? unitIO
                   : HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h)
                       .Choose(args => Conversions.Present(Shows(args), args))
                       .Subscribe(args => Run(plan.Transparent, args, nameof(DisplayPipeline.PreDrawTransparentObjects)))
               from after in plan.After is null ? unitIO
                   : IO.lift(conduit.Scope.Compile).Bind(matches =>
                       HostEvent.Of<DrawObjectEventArgs>(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h)
                           .Choose(args => Conversions.Present(Shows(args) && args.RhinoObject is { } obj && matches(obj), args))
                           .Subscribe(args => Run(plan.After, args, nameof(DisplayPipeline.PostDrawObject))))
               select (plan.Conduits(conduit.Binding is ConduitBinding.Bound { Exclusive: true }), plan.Lists);
    }

    private sealed record Plan {
        internal Action<CalculateBoundingBoxEventArgs>? Box { get; init; }
        internal Action<CalculateBoundingBoxEventArgs>? Zoom { get; init; }
        internal Action<CullObjectEventArgs>? Cull { get; init; }
        internal Action<FrameStartContext>? Start { get; init; }
        internal Action<DrawObjectEventArgs>? Before { get; init; }
        internal Action<DrawObjectEventArgs>? After { get; init; }
        internal Action<DrawEventArgs>? Pre { get; init; }
        internal Action<DrawEventArgs>? Transparent { get; init; }
        internal Action<DrawEventArgs>? Post { get; init; }
        internal Action<DrawEventArgs>? Foreground { get; init; }
        internal Action<DrawEventArgs>? Overlay { get; init; }
        internal Seq<Pixels> Readers { get; init; }
        internal Seq<rhino_handle> Lists { get; init; }

        internal Plan Scene(FrameStage stage, Func<BoundingBox> bounds, Action<DisplayPipeline> draw, bool zoom, bool capture) {
            Option<BoundingBox> BoxOf(CalculateBoundingBoxEventArgs args) => capture || !FrameStage.Completes(args.Display) ? Conversions.Present(bounds()) : None;
            Plan visible = At(stage, args => draw(args.Display), capture).Include(BoxOf, zoom: false);
            return zoom ? visible.Include(BoxOf, zoom: true) : visible;
        }

        internal Plan Include(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box, bool zoom) {
            void Add(CalculateBoundingBoxEventArgs args) => box(args).Iter(args.IncludeBoundingBox);
            return zoom ? this with { Zoom = Zoom + Add } : this with { Box = Box + Add };
        }

        internal Plan At(FrameStage stage, Action<DrawEventArgs> draw, bool capture) {
            void Screen(DrawEventArgs args) => (FrameStage.Completes(args.Display) ? null : draw)?.Invoke(args);
            void Captured(DrawEventArgs args) => (FrameStage.Completes(args.Display) ? draw : null)?.Invoke(args);
            Action<DrawEventArgs> active = capture ? draw : Screen;
            return stage.Map<Func<Plan>>(
                beforeObjects: () => this with { Pre = Pre + active },
                beforeTransparentObjects: () => this with { Transparent = Transparent + active },
                afterObjects: () => this with { Post = Post + active },
                foreground: () => this with { Foreground = Foreground + active },
                overlay: () => this with { Foreground = capture ? Foreground + Captured : Foreground, Overlay = Overlay + Screen })();
        }

        internal Seq<DisplayConduit> Conduits(bool exclusive) {
            static Seq<DisplayConduit> For<T>(Action<T>? handlers, Func<Action<T>, DisplayConduit> make) => handlers is null ? [] : [make(handlers)];
            Action<PostProcessFrameBufferEventArgs>? pixels = Readers.IsEmpty ? null : Readback(Readers);
            return exclusive && (Box is not null || Zoom is not null || Pre is not null || Post is not null || Foreground is not null || Overlay is not null
                    || Cull is not null || Before is not null || pixels is not null)
                ? [pixels is null ? new Exclusive(this) : new ExclusivePixels(this, pixels)]
                : [
                    .. For(Box, static draw => new BoundsConduit(draw)),
                    .. For(Zoom, static draw => new ZoomConduit(draw)),
                    .. For(Cull, static draw => new CullingConduit(draw)),
                    .. For(Before, static draw => new ObjectConduit(draw)),
                    .. For(Pre, static draw => new BeforeConduit(draw)),
                    .. For(Post, static draw => new AfterConduit(draw)),
                    .. For(Foreground, static draw => new ForegroundConduit(draw)),
                    .. For(Overlay, static draw => new OverlayConduit(draw)),
                    .. For(pixels, static draw => new PixelsConduit(draw)),
                ];
        }
    }

    // --- [FRAME BUFFER]

    private static unsafe IO<Unit> Beginning(Action<FrameStartContext> start)
        => Native.Available
            ? Native.Register(nameof(FrameStart), start, static (session, context, handle) =>
                HostNative.rhino_frame_start_add(session, new() { @on = &Begin, released = &Native.Released, context = context }, handle)).Map(unit)
            : HostEvent.Of<InitFrameBufferEventArgs>(static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h)
                .Subscribe(args => {
                    RhinoViewport viewport = Native.Pipeline(ManagedPipeline(args)).Viewport;
                    rhino_frame_fill fill = default;
                    start(new FrameStartContext(new rhino_frame_start {
                        viewport = viewport.Id,
                        document = viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
                        page_space = viewport.ViewportType is ViewportType.PageViewMainViewport,
                        fill = &fill,
                    }));
                    if (fill.set)
                        args.SetFill(Native.Argb(fill.top_left), Native.Argb(fill.bottom_left), Native.Argb(fill.top_right), Native.Argb(fill.bottom_right));
                });

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint ManagedPipeline(InitFrameBufferEventArgs args);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Begin(void* context, rhino_frame_start* frame)
        => Native.Dispatch<Action<FrameStartContext>>(context, start => {
            start(new FrameStartContext(*frame));
            return rhino_status.done;
        });

    private static unsafe Action<PostProcessFrameBufferEventArgs> Readback(Seq<Pixels> readers) {
        ImmutableArray<(bool Alpha, bool BottomUp, ImmutableArray<Pixels> Readers)> formats =
            [.. readers.GroupAdjacent(static row => (row.Alpha, row.BottomUp), static (key, rows) => (key.Alpha, key.BottomUp, rows.ToImmutableArray()))];
        return args => {
            Size size = args.FrameBufferSize;
            _ = PixelExtent.Validated(size.Width, size.Height).Bind(Fin<Unit> (extent) => {
                DisplayPixelFormat format = DisplayPixelFormat.Bgra8;
                int stride = extent.Width * format.Bytes;
                using MemoryOwner<byte> buffer = MemoryOwner<byte>.Allocate(stride * extent.Height);
                foreach ((bool alpha, bool bottomUp, ImmutableArray<Pixels> group) in formats) {
                    bool copied;
                    fixed (byte* data = buffer.Span)
                        copied = args.TryCopyFrameBuffer((nint)data, bottomUp ? -stride : stride, buffer.Length, alpha);
                    if (!copied) {
                        _ = Session.Failed(Fault.Of(RhinoReason.Declined, extent), nameof(args.TryCopyFrameBuffer));
                        continue;
                    }

                    foreach (Pixels reader in group)
                        _ = Try.lift(() => reader.Read(args.Viewport, new PixelView(extent, stride, format, buffer.Span, bottomUp)))
                            .Run().IfFail(static error => Session.Failed(error, nameof(Pixels)));
                }

                return unit;
            }).IfFail(static error => Session.Failed(error, nameof(Pixels)));
        };
    }

    // --- [CALLBACKS]

    private static void Run<T>(Action<T>? handlers, T args, [CallerMemberName] string operation = "") where T : allows ref struct {
        foreach (Action<T> handler in Delegate.EnumerateInvocationList(handlers))
            try {
                handler(args);
            } catch (Exception error) {
                _ = Session.Failed(Error.New(error), operation);
            }
    }

    private sealed class BoundsConduit(Action<CalculateBoundingBoxEventArgs> draw) : DisplayConduit {
        protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => Run(draw, e);
    }

    private sealed class ZoomConduit(Action<CalculateBoundingBoxEventArgs> draw) : DisplayConduit {
        protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => Run(draw, e);
    }

    private sealed class CullingConduit(Action<CullObjectEventArgs> draw) : DisplayConduit {
        protected override void ObjectCulling(CullObjectEventArgs e) => Run(draw, e);
    }

    private sealed class ObjectConduit(Action<DrawObjectEventArgs> draw) : DisplayConduit {
        protected override void PreDrawObject(DrawObjectEventArgs e) => Run(draw, e);
    }

    private sealed class BeforeConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void PreDrawObjects(DrawEventArgs e) => Run(draw, e);
    }

    private sealed class AfterConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void PostDrawObjects(DrawEventArgs e) => Run(draw, e);
    }

    private sealed class ForegroundConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void DrawForeground(DrawEventArgs e) => Run(draw, e);
    }

    private sealed class OverlayConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void DrawOverlay(DrawEventArgs e) => Run(draw, e);
    }

    private sealed class PixelsConduit(Action<PostProcessFrameBufferEventArgs> read) : DisplayConduit {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => Run(read, e);
    }

    private class Exclusive(Plan plan) : DisplayConduit {
        protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => Run(plan.Box, e);
        protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => Run(plan.Zoom, e);
        protected override void ObjectCulling(CullObjectEventArgs e) => Run(plan.Cull, e);
        protected override void PreDrawObject(DrawObjectEventArgs e) => Run(plan.Before, e);
        protected override void PreDrawObjects(DrawEventArgs e) => Run(plan.Pre, e);
        protected override void PostDrawObjects(DrawEventArgs e) => Run(plan.Post, e);
        protected override void DrawForeground(DrawEventArgs e) => Run(plan.Foreground, e);
        protected override void DrawOverlay(DrawEventArgs e) => Run(plan.Overlay, e);
    }

    private sealed class ExclusivePixels(Plan plan, Action<PostProcessFrameBufferEventArgs> read) : Exclusive(plan) {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => Run(read, e);
    }
}
