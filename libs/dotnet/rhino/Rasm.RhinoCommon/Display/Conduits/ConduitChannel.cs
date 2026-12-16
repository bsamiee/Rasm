using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rhino.Display;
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

public closed record ConduitChannel {
    public sealed record Bounds(Func<CalculateBoundingBoxEventArgs, Option<BoundingBox>> Box, bool ZoomExtents = false) : ConduitChannel;
    public sealed record Culling(Func<CullObjectEventArgs, bool> Culled) : ConduitChannel;
    public sealed record FrameStart(Action<InitFrameBufferEventArgs> Draw) : ConduitChannel;
    public sealed record BeforeObject(Func<DrawObjectEventArgs, bool> Draws) : ConduitChannel;
    public sealed record AfterObject(Action<DrawObjectEventArgs> Draw) : ConduitChannel;
    public sealed record Drawn(FrameStage Stage, Action<DrawEventArgs> Draw) : ConduitChannel;
    public sealed record Figures(Atom<Seq<Figure>> Shown, FrameStage Stage) : ConduitChannel;
    public sealed record Pixels(Action<RhinoViewport, PixelView> Read, bool Alpha = false, bool BottomUp = false) : ConduitChannel;
    public sealed record Widget(ShownWidget Shown) : ConduitChannel;

    // --- [HOSTS]

    internal IO<Seq<DisplayConduit>> Hosted(ObjectScope scope, Func<RhinoViewport, bool> shows, IO<Unit> redrawn)
        => this switch {
            Bounds bounds => IO.pure(Seq<DisplayConduit>(bounds.ZoomExtents ? new ZoomExtentsConduit(bounds.Box) : new BoundsConduit(bounds.Box))),
            Culling culling => IO.pure(Seq<DisplayConduit>(new CullingConduit(scope.Selection is SelectionScope.Unselected
                ? args => !scope.Accepts(args.RhinoObject) || culling.Culled(args)
                : culling.Culled))),
            BeforeObject before => IO.pure(Seq<DisplayConduit>(new BeforeObjectConduit(scope.Selection is SelectionScope.Unselected
                ? args => !scope.Accepts(args.RhinoObject) || before.Draws(args)
                : before.Draws))),
            FrameStart start => HostEvent.Of<InitFrameBufferEventArgs>(
                    static handler => DisplayPipeline.InitFrameBuffer += handler, static handler => DisplayPipeline.InitFrameBuffer -= handler)
                .Choose(args => Conversions.Present(shows(PipelineDefinition.Wrapped(Pipeline(args)).Viewport), args))
                .Subscribe(start.Draw).Map(static _ => Seq<DisplayConduit>()),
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

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint Pipeline(InitFrameBufferEventArgs args);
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

    private unsafe Fin<Unit> Copy(PostProcessFrameBufferEventArgs e, Size size, int stride) {
        int length = stride * size.Height;
        _frame = length > _frame.Length ? GC.AllocateUninitializedArray<byte>(length, pinned: true) : _frame;
        fixed (byte* destination = _frame) {
            return Fault.Unless(e.TryCopyFrameBuffer((nint)destination, channel.BottomUp ? -stride : stride, length, channel.Alpha), RhinoReason.Declined, size)
                .Map(_ => {
                    channel.Read(e.Viewport, new PixelView(size, stride, DisplayPixelFormat.Bgra8, _frame.AsSpan(0, length), channel.BottomUp));
                    return unit;
                });
        }
    }

    protected override void OnEnable(bool enable) => _frame = enable ? _frame : [];
}
