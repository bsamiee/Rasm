using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FrameStage {
    public static readonly FrameStage BeforeObjects = new(static (draw, _) => IO.pure(Seq<DisplayConduit>(new BeforeObjectsConduit(draw))));
    public static readonly FrameStage BeforeTransparentObjects = new(static (draw, shows) =>
        HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PreDrawTransparentObjects += handler, static handler => DisplayPipeline.PreDrawTransparentObjects -= handler)
            .Choose(args => Conversions.Present(shows(args.Viewport), args))
            .Subscribe(draw).Map(static _ => Seq<DisplayConduit>()));
    public static readonly FrameStage AfterObjects = new(static (draw, _) => IO.pure(Seq<DisplayConduit>(new AfterObjectsConduit(draw))));
    public static readonly FrameStage Foreground = new(static (draw, _) => IO.pure(Seq<DisplayConduit>(new ForegroundConduit(draw))));
    public static readonly FrameStage Overlay = new(static (draw, _) => IO.pure(Seq<DisplayConduit>(new OverlayConduit(draw))));

    [UseDelegateFromConstructor]
    internal partial IO<Seq<DisplayConduit>> Hosted(Action<DrawEventArgs> draw, Func<RhinoViewport, bool> shows);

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
    public sealed record Drawn(FrameStage Stage, Action<DrawEventArgs> Draw) : ConduitChannel;
    public sealed record Figures(Atom<Seq<Figure>> Shown, FrameStage Stage) : ConduitChannel;
    public sealed record Pixels(Action<RhinoViewport, PixelView> Read, bool Alpha = false, bool BottomUp = false) : ConduitChannel;
    public sealed record Widget(ShownWidget Shown) : ConduitChannel;

    // --- [HOSTS]

    internal IO<Seq<DisplayConduit>> Hosted(ObjectScope scope, Func<Guid, uint, ActiveSpace, bool> contains, Func<RhinoViewport, bool> shows, IO<Unit> redrawn)
        => this switch {
            Bounds bounds => IO.pure(Seq<DisplayConduit>(bounds.ZoomExtents ? new ZoomExtentsConduit(bounds.Box) : new BoundsConduit(bounds.Box))),
            Culling culling => IO.pure(Seq<DisplayConduit>(new CullingConduit(scope.Selection is SelectionScope.Unselected
                ? args => !scope.Accepts(args.RhinoObject) || culling.Culled(args)
                : culling.Culled))),
            BeforeObject before => IO.pure(Seq<DisplayConduit>(new BeforeObjectConduit(scope.Selection is SelectionScope.Unselected
                ? args => !scope.Accepts(args.RhinoObject) || before.Draws(args)
                : before.Draws))),
            FrameStart start => Starting(new FrameStartHandler(contains, start.Draw)),
            AfterObject after => IO.lift(() => (Holds: scope.Predicate, Frame: new FrameScope(shows))).Bind(held =>
                HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PreDrawObjects += handler, static handler => DisplayPipeline.PreDrawObjects -= handler)
                    .Subscribe(args => held.Frame.Open(args.Viewport))
                >> HostEvent.Of<DrawObjectEventArgs>(static handler => DisplayPipeline.PostDrawObject += handler, static handler => DisplayPipeline.PostDrawObject -= handler)
                    .Choose(args => Conversions.Present(held.Frame.Shows(args.Viewport) && args.RhinoObject is { } drawn && held.Holds(drawn), args))
                    .Subscribe(after.Draw).Map(static _ => Seq<DisplayConduit>())),
            Drawn drawn => drawn.Stage.Hosted(drawn.Draw, shows),
            Figures figures => from draw in Figure.Drawn(figures.Shown)
                               from conduits in figures.Stage.Hosted(args => draw.Draw(args.Display), shows)
                               from changed in HostEvent.Of(figures.Shown).Within(_ => redrawn)
                               select conduits.Add(new BoundsConduit(_ => Conversions.Present(draw.Bounds()))),
            Pixels pixels => IO.pure(Seq<DisplayConduit>(new PixelsConduit(pixels))),
            Widget => IO.pure(Seq<DisplayConduit>()),
        };

    private static unsafe IO<Seq<DisplayConduit>> Starting(FrameStartHandler held)
        => IO.lift(static () => Native.Available).Bind(available => available
            ? Native.Register(nameof(FrameStart), held, static (session, context, handle) =>
                    HostNative.rhino_frame_start_add(session, new() { on = &Beginning, released = &Native.Released, context = context }, handle))
                .Map(static _ => Seq<DisplayConduit>())
            : HostEvent.Of<InitFrameBufferEventArgs>(
                    static handler => DisplayPipeline.InitFrameBuffer += handler, static handler => DisplayPipeline.InitFrameBuffer -= handler)
                .Subscribe(args => BeginManaged(held, args))
                .Map(static _ => Seq<DisplayConduit>()));

    private static unsafe void BeginManaged(FrameStartHandler held, InitFrameBufferEventArgs args) {
        RhinoViewport viewport = PipelineDefinition.Wrapped(ManagedPipeline(args)).Viewport;
        rhino_frame_fill fill = default;
        held.Run(new FrameStartContext(new rhino_frame_start {
            viewport = viewport.Id,
            document = viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
            page_space = viewport.ViewportType is ViewportType.PageViewMainViewport,
            fill = &fill,
        }));
        Action<Color, Color, Color, Color>? paint = fill.set ? args.SetFill : null;
        paint?.Invoke(Native.Argb(fill.top_left), Native.Argb(fill.bottom_left), Native.Argb(fill.top_right), Native.Argb(fill.bottom_right));
    }

    // The managed frame initialization event exposes fill setters. The SDK supplies the viewport through the native conduit on macOS.
    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint ManagedPipeline(InitFrameBufferEventArgs args);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Beginning(void* context, rhino_frame_start* frame)
        => Native.Dispatch<FrameStartHandler>(context, held => {
            held.Run(new FrameStartContext(*frame));
            return rhino_status.done;
        });

    private sealed record FrameStartHandler(Func<Guid, uint, ActiveSpace, bool> Contains, Action<FrameStartContext> Draw) {
        public void Run(FrameStartContext frame) => (Contains(frame.Viewport, frame.Document, frame.Space) ? Draw : null)?.Invoke(frame);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FrameScope(Func<RhinoViewport, bool> shows) {
    private (Guid Viewport, bool Shown) _drawing;

    public void Open(RhinoViewport viewport) => _drawing = (viewport.Id, shows(viewport));

    public bool Shows(RhinoViewport viewport) {
        Guid id = viewport.Id;
        _drawing = _drawing.Viewport == id ? _drawing : (id, shows(viewport));
        return _drawing.Shown;
    }
}

file sealed class BoundsConduit(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => box(e).Iter(e.IncludeBoundingBox);
}

file sealed class ZoomExtentsConduit(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> box) : DisplayConduit {
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => box(e).Iter(e.IncludeBoundingBox);
}

file sealed class CullingConduit(Func<CullObjectEventArgs, bool> culled) : DisplayConduit {
    protected override void ObjectCulling(CullObjectEventArgs e) => e.CullObject |= culled(e);
}

file sealed class BeforeObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PreDrawObjects(DrawEventArgs e) => draw(e);
}

file sealed class BeforeObjectConduit(Func<DrawObjectEventArgs, bool> draws) : DisplayConduit {
    protected override void PreDrawObject(DrawObjectEventArgs e) => e.DrawObject &= draws(e);
}

file sealed class AfterObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PostDrawObjects(DrawEventArgs e) => draw(e);
}

file sealed class ForegroundConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) => draw(e);
}

file sealed class OverlayConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) => ignore(FrameStage.Completes(e.Display) ? fun(draw)(e) : unit);

    protected override void DrawOverlay(DrawEventArgs e) => ignore(FrameStage.Completes(e.Display) ? unit : fun(draw)(e));
}

file sealed class PixelsConduit(ConduitChannel.Pixels channel) : DisplayConduit {
    private byte[] _frame = [];

    protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
        Size size = e.FrameBufferSize;
        _ = PixelExtent.Validated(size.Width, size.Height)
            .Bind(extent => Copy(e, size, extent.Width * DisplayPixelFormat.Bgra8.Layout.GetBytesPerPixel()))
            .IfFail(static error => Session.Failed(error, nameof(PostProcessFrameBuffer)));
    }

    private Fin<Unit> Copy(PostProcessFrameBufferEventArgs e, Size size, int stride) {
        int length = stride * size.Height;
        _frame = length > _frame.Length ? GC.AllocateUninitializedArray<byte>(length) : _frame;
        return Fault.Unless(e.TryCopyFrameBuffer(_frame, channel.BottomUp ? -stride : stride, channel.Alpha), RhinoReason.Declined, size)
            .Map(_ => {
                channel.Read(e.Viewport, new PixelView(size, stride, DisplayPixelFormat.Bgra8, _frame.AsSpan(0, length), channel.BottomUp));
                return unit;
            });
    }

    protected override void OnEnable(bool enable) => _frame = enable ? _frame : [];
}
