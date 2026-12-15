using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate void FrameReader(RhinoViewport viewport, PixelView frame);

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FrameStage {
    public static readonly FrameStage BeforeObjects = new(static (draw, _) => new ChannelHost.Managed(new BeforeObjectsConduit(draw)));
    public static readonly FrameStage BeforeTransparentObjects = new(static (draw, shows) => new ChannelHost.Raised(
        HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PreDrawTransparentObjects += handler, static handler => DisplayPipeline.PreDrawTransparentObjects -= handler)
            .Choose(args => Conversions.Present(shows(args.Viewport), args))
            .Subscribe(draw)));
    public static readonly FrameStage AfterObjects = new(static (draw, _) => new ChannelHost.Managed(new AfterObjectsConduit(draw)));
    public static readonly FrameStage Foreground = new(static (draw, _) => new ChannelHost.Managed(new ForegroundConduit(draw)));
    public static readonly FrameStage Overlay = new(static (draw, _) => new ChannelHost.Managed(new OverlayConduit(draw)));

    [UseDelegateFromConstructor]
    internal partial ChannelHost Hosted(Action<DrawEventArgs> draw, Func<RhinoViewport, bool> shows);
}

internal closed record ChannelHost {
    public sealed record Managed(DisplayConduit Conduit) : ChannelHost;
    public sealed record Raised(IO<Unit> Subscribed) : ChannelHost;
}

public closed record ConduitChannel {
    public sealed record Bounds(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> Box, bool ZoomExtents = false) : ConduitChannel;
    public sealed record Culling(Func<CullObjectEventArgs, bool> Culled) : ConduitChannel;
    public sealed record FrameStart(Action<InitFrameBufferEventArgs> Draw) : ConduitChannel;
    public sealed record BeforeObject(Func<DrawObjectEventArgs, bool> Draws) : ConduitChannel;
    public sealed record AfterObject(Action<DrawObjectEventArgs> Draw) : ConduitChannel;
    public sealed record Drawn(FrameStage Stage, Action<DrawEventArgs> Draw) : ConduitChannel;
    public sealed record Figures(Atom<Seq<Figure>> Shown, FrameStage Stage) : ConduitChannel;
    public sealed record Pixels(FrameReader Read, bool Alpha = false) : ConduitChannel;
    public sealed record Widget(ShownWidget Shown) : ConduitChannel;

    // --- [HOSTS]

    internal Option<ShownWidget> Listed
        => this switch {
            Widget { Shown: var shown } => Some(shown),
            Bounds or Culling or FrameStart or BeforeObject or AfterObject or Drawn or Figures or Pixels => None,
        };

    internal IO<Seq<ChannelHost>> Hosted(ObjectScope scope, Func<RhinoViewport, bool> shows, IO<Unit> redrawn)
        => this switch {
            Bounds { Box: var box, ZoomExtents: var zoom } => IO.pure(Seq<ChannelHost>(new ChannelHost.Managed(zoom ? new ZoomExtentsConduit(box) : new BoundsConduit(box)))),
            Culling { Culled: var culled } => IO.pure(Seq<ChannelHost>(new ChannelHost.Managed(new CullingConduit(scope.Selection is SelectionScope.Unselected
                ? args => scope.Accepts(args.RhinoObject) && culled(args)
                : culled)))),
            FrameStart { Draw: var draw } => IO.pure(Seq<ChannelHost>(new ChannelHost.Raised(
                HostEvent.Of<InitFrameBufferEventArgs>(static handler => DisplayPipeline.InitFrameBuffer += handler, static handler => DisplayPipeline.InitFrameBuffer -= handler)
                    .Choose(args => Conversions.Present(shows(PipelineDefinition.Wrapped(FramePipeline(args)).Viewport), args))
                    .Subscribe(draw)))),
            BeforeObject { Draws: var draws } => IO.pure(Seq<ChannelHost>(new ChannelHost.Managed(new BeforeObjectConduit(scope.Selection is SelectionScope.Unselected
                ? args => !scope.Accepts(args.RhinoObject) || draws(args)
                : draws)))),
            AfterObject { Draw: var draw } => IO.pure(Seq<ChannelHost>(new ChannelHost.Raised(Scoped(scope, shows, draw)))),
            Drawn { Stage: var stage, Draw: var draw } => IO.pure(Seq(stage.Hosted(draw, shows))),
            Figures { Shown: var shown, Stage: var stage } => Figure.Drawn(shown).Map(draw => Seq(
                new ChannelHost.Managed(new BoundsConduit(_ => Conversions.Present(shown.Value.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds))))),
                stage.Hosted(args => draw(args.Display), shows),
                new ChannelHost.Raised(HostEvent.Of(shown).Within(_ => redrawn)))),
            Pixels { Read: var read, Alpha: var alpha } => IO.pure(Seq<ChannelHost>(new ChannelHost.Managed(new PixelsConduit(read, alpha)))),
            Widget => IO.pure(Seq<ChannelHost>()),
        };

    private static IO<Unit> Scoped(ObjectScope scope, Func<RhinoViewport, bool> shows, Action<DrawObjectEventArgs> draw) {
        FrozenSet<Guid> ids = scope.Objects.ToFrozenSet();
        FrameScope frame = new(shows);
        return HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PreDrawObjects += handler, static handler => DisplayPipeline.PreDrawObjects -= handler)
                .Subscribe(args => frame.Open(args.Viewport))
            >> HostEvent.Of<DrawObjectEventArgs>(static handler => DisplayPipeline.PostDrawObject += handler, static handler => DisplayPipeline.PostDrawObject -= handler)
                .Choose(args => Conversions.Present(frame.Shows(args.Viewport) && (args.RhinoObject is not { } drawn || scope.Holds(drawn, ids)), args))
                .Subscribe(draw);
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint FramePipeline(InitFrameBufferEventArgs args);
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
    protected override void DrawOverlay(DrawEventArgs e) => draw(e);
}

file sealed class PixelsConduit(FrameReader read, bool alpha) : DisplayConduit {
    private byte[] _frame = [];

    protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
        Size size = e.FrameBufferSize;
        int stride = size.Width * DisplayPixelFormat.Bgra8.Bytes;
        int length = stride * size.Height;
        _frame = length > _frame.Length ? GC.AllocateUninitializedArray<byte>(length, pinned: true) : _frame;
        Conversions.Present(length > 0 && e.TryCopyFrameBuffer(Marshal.UnsafeAddrOfPinnedArrayElement(_frame, 0), stride, length, alpha), length)
            .Iter(copied => read(e.Viewport, new PixelView(size, stride, DisplayPixelFormat.Bgra8, _frame.AsSpan(0, copied))));
    }

    protected override void OnEnable(bool enable) => _frame = enable ? _frame : [];
}
