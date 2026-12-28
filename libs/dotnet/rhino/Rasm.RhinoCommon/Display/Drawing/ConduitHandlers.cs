using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ConduitHandlers(ViewConduit owner, Func<Guid, uint, ActiveSpace, bool> contains, IO<Unit> redraw) {
    private readonly DrawState _half = new() { Side = owner.Side };

    // --- [REGISTRATION]

    internal IO<Seq<DisplayConduit>> Registered(Seq<ConduitContent> contents)
        => from before in owner.PreDrawObjects.MapM(Compiled)
           from transparent in owner.PreDrawTransparentObjects.MapM(Compiled)
           from after in owner.PostDrawObjects.MapM(Compiled)
           from foreground in owner.DrawForeground.MapM(Compiled)
           from overlay in owner.DrawOverlay.MapM(Compiled)
           let shown = contents.Map(static content => (
               Draw: act((DrawEventArgs args) => ignore(Session.Run(content.Draw(args.Display)))),
               Bounds: Some<Func<BoundingBox>>(() => Session.Run(content.Bounds).IfFail(BoundingBox.Empty)))).Strict()
           let bounds = (before + transparent + after + shown + foreground + overlay).Choose(static row => row.Bounds)
               .Map(static read => act((CalculateBoundingBoxEventArgs args) => Conversions.Present(read()).Iter(args.IncludeBoundingBox))).Strict()
           from started in when(!owner.InitFrameBuffer.IsEmpty, Started()).As()
           from pretransparent in Joined(Kept(Draws(transparent)), nameof(ViewConduit.PreDrawTransparentObjects)).Traverse(draw =>
               HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h)
                   .Choose(args => Conversions.Present(Shows(args), args)).Subscribe(draw)).As()
           from drawn in Joined(Kept(owner.PostDrawObject), nameof(ViewConduit.PostDrawObject)).Traverse(draw =>
               IO.lift(owner.Scope.Compile).Bind(matches =>
                   HostEvent.Of<DrawObjectEventArgs>(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h)
                       .Choose(args => Conversions.Present(Shows(args) && args.RhinoObject is { } obj && matches(obj), args)).Subscribe(draw))).As()
           select Conduits(new Channels(
               Joined(owner.CalculateBoundingBox + bounds, nameof(ViewConduit.CalculateBoundingBox)),
               Joined(owner.CalculateBoundingBoxZoomExtents + (owner.ZoomExtents ? bounds : []), nameof(ViewConduit.CalculateBoundingBoxZoomExtents)),
               Joined(owner.ObjectCulling.Map(cull => act((CullObjectEventArgs args) => (Serves(args.RhinoObject) ? cull : null)?.Invoke(args))), nameof(ViewConduit.ObjectCulling)),
               Joined(Kept(owner.PreDrawObject).Map(draw => act((DrawObjectEventArgs args) => (Serves(args.RhinoObject) ? draw : null)?.Invoke(args))), nameof(ViewConduit.PreDrawObject)),
               Joined(Kept(Draws(before)), nameof(ViewConduit.PreDrawObjects)),
               Joined(Kept(Draws(after + shown)), nameof(ViewConduit.PostDrawObjects)),
               Joined(Kept(Draws(foreground)) + (owner.InCaptures ? Kept(Draws(overlay)).Map(During(captures: true)) : []), nameof(ViewConduit.DrawForeground)),
               Joined(Kept(Draws(overlay)).Map(During(captures: false)), nameof(ViewConduit.DrawOverlay)),
               Joined(owner.PostProcessFrameBuffer.Map(static reading => act((PostProcessFrameBufferEventArgs args) => Read(reading, args))), nameof(ViewConduit.PostProcessFrameBuffer))));

    private IO<(Action<DrawEventArgs> Draw, Option<Func<BoundingBox>> Bounds)> Compiled(StageDrawing drawing)
        => drawing switch {
            Action<DrawEventArgs> draw => IO.pure((Draw: draw, Bounds: Option<Func<BoundingBox>>.None)),
            Seq<Figure> figures => Compiled(Atom(figures)),
            Atom<Seq<Figure>> shown => Figure.Drawn(shown, redraw).Map(static scene =>
                (Draw: act((DrawEventArgs args) => scene.Draw(args.Display)), Bounds: Some(scene.Bounds))),
        };

    private Option<Action<T>> Joined<T>(Seq<Action<T>> handlers, string stage) where T : DrawEventArgs {
        ImmutableArray<Action<T>> each = [.. handlers];
        return Conversions.Present<Action<T>>(each.Length > 0, args => {
            if (!owner.InCaptures && args.Display.IsCapturing) return;
            foreach (Action<T> handler in each)
                _ = Try.lift(() => handler(args)).Run().IfFail(error => Session.Failed(error, stage));
        });
    }

    private Seq<Action<T>> Kept<T>(Seq<Action<T>> draws) where T : DrawEventArgs
        => owner.Side.IsNone ? draws : draws.Map(draw => act((T args) => ignore(_half.Around(_ => Try.lift(() => draw(args)).Run())(args.Display).ThrowIfFail())));

    private static Seq<Action<DrawEventArgs>> Draws(Seq<(Action<DrawEventArgs> Draw, Option<Func<BoundingBox>> Bounds)> rows) => rows.Map(static row => row.Draw);

    private static Func<Action<DrawEventArgs>, Action<DrawEventArgs>> During(bool captures)
        => draw => args => (args.Display.IsCapturing == captures ? draw : null)?.Invoke(args);

    private bool Serves(RhinoObject subject) => owner.Scope.Selection is not SelectionFilter.Unselected || owner.Scope.MatchesSelection(subject);

    private bool Shows(DrawEventArgs args)
        => (owner.Binding.IsNone && owner.Space is ActiveSpace.None)
            || (args.Viewport is { } viewport && contains(viewport.Id, args.RhinoDoc?.RuntimeSerialNumber ?? viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
                viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace));

    // --- [FRAME_BUFFER]

    private unsafe IO<Unit> Started() {
        Action<rhino_frame_start> start = frame => {
            if (!contains(frame.viewport, frame.document, frame.page_space ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace)) return;
            foreach (Action<FrameStartContext> fill in owner.InitFrameBuffer)
                _ = Try.lift(() => fill(new FrameStartContext(frame))).Run().IfFail(static error => Session.Failed(error, nameof(ViewConduit.InitFrameBuffer)));
        };
        return owner.InCaptures && Native.Available
            ? Native.Register(nameof(ViewConduit.InitFrameBuffer), start, static (session, context, handle) =>
                HostNative.rhino_frame_start_add(session, new() { @on = &Begin, released = &Native.Released, context = context }, handle)).Map(unit)
            : HostEvent.Of<InitFrameBufferEventArgs>(static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h)
                .Subscribe(args => {
                    DisplayPipeline pipeline = Native.Pipeline(ManagedPipeline(args));
                    if ((!owner.InCaptures && pipeline.IsCapturing) || pipeline.Viewport is not { } viewport) return;
                    rhino_frame_fill fill = default;
                    start(new rhino_frame_start {
                        viewport = viewport.Id,
                        document = viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u,
                        page_space = viewport.ViewportType is ViewportType.PageViewMainViewport,
                        fill = &fill,
                    });
                    if (fill.set)
                        args.SetFill(Native.Argb(fill.top_left), Native.Argb(fill.bottom_left), Native.Argb(fill.top_right), Native.Argb(fill.bottom_right));
                });
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint ManagedPipeline(InitFrameBufferEventArgs args);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Begin(void* context, rhino_frame_start* frame)
        => Native.Dispatch<Action<rhino_frame_start>>(context, start => {
            start(*frame);
            return rhino_status.done;
        });

    private static unsafe void Read(FrameBufferReading reading, PostProcessFrameBufferEventArgs args) {
        if (args.Viewport is not { } viewport || args.FrameBufferSize is not { Width: > 0, Height: > 0 } size) return;
        DisplayPixelFormat format = DisplayPixelFormat.Bgra8;
        int stride = size.Width * format.Bytes;
        using MemoryOwner<byte> buffer = MemoryOwner<byte>.Allocate(stride * size.Height);
        fixed (byte* data = buffer.Span)
            _ = Fault.Unless(args.TryCopyFrameBuffer((nint)data, reading.BottomUp ? -stride : stride, buffer.Length, reading.Alpha), RhinoReason.Declined, size).ThrowIfFail();
        reading.Read(viewport, new PixelView(size, stride, format, buffer.Span, reading.BottomUp));
    }

    // --- [CONDUITS]

    private sealed record Channels(
        Option<Action<CalculateBoundingBoxEventArgs>> Box, Option<Action<CalculateBoundingBoxEventArgs>> Zoom,
        Option<Action<CullObjectEventArgs>> Cull, Option<Action<DrawObjectEventArgs>> Object,
        Option<Action<DrawEventArgs>> Before, Option<Action<DrawEventArgs>> After, Option<Action<DrawEventArgs>> Foreground, Option<Action<DrawEventArgs>> Overlay,
        Option<Action<PostProcessFrameBufferEventArgs>> Pixels);

    private Seq<DisplayConduit> Conduits(Channels channels) {
        Seq<DisplayConduit> each = Seq(
            channels.Box.Map<DisplayConduit>(static draw => new BoundsConduit(draw)),
            channels.Zoom.Map<DisplayConduit>(static draw => new ZoomConduit(draw)),
            channels.Cull.Map<DisplayConduit>(static draw => new CullingConduit(draw)),
            channels.Object.Map<DisplayConduit>(static draw => new ObjectConduit(draw)),
            channels.Before.Map<DisplayConduit>(static draw => new BeforeConduit(draw)),
            channels.After.Map<DisplayConduit>(static draw => new AfterConduit(draw)),
            channels.Foreground.Map<DisplayConduit>(static draw => new ForegroundConduit(draw)),
            channels.Overlay.Map<DisplayConduit>(static draw => new OverlayConduit(draw)),
            channels.Pixels.Map<DisplayConduit>(static draw => new PixelsConduit(draw))).Somes().Strict();
        return owner.Binding.Exists(static target => target.Exclusive) && !each.IsEmpty
            ? [channels.Pixels.Match<DisplayConduit>(Some: draw => new ExclusivePixels(channels, draw), None: () => new Exclusive(channels))]
            : each;
    }

    private sealed class BoundsConduit(Action<CalculateBoundingBoxEventArgs> draw) : DisplayConduit {
        protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => draw(e);
    }

    private sealed class ZoomConduit(Action<CalculateBoundingBoxEventArgs> draw) : DisplayConduit {
        protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => draw(e);
    }

    private sealed class CullingConduit(Action<CullObjectEventArgs> draw) : DisplayConduit {
        protected override void ObjectCulling(CullObjectEventArgs e) => draw(e);
    }

    private sealed class ObjectConduit(Action<DrawObjectEventArgs> draw) : DisplayConduit {
        protected override void PreDrawObject(DrawObjectEventArgs e) => draw(e);
    }

    private sealed class BeforeConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void PreDrawObjects(DrawEventArgs e) => draw(e);
    }

    private sealed class AfterConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void PostDrawObjects(DrawEventArgs e) => draw(e);
    }

    private sealed class ForegroundConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void DrawForeground(DrawEventArgs e) => draw(e);
    }

    private sealed class OverlayConduit(Action<DrawEventArgs> draw) : DisplayConduit {
        protected override void DrawOverlay(DrawEventArgs e) => draw(e);
    }

    private sealed class PixelsConduit(Action<PostProcessFrameBufferEventArgs> read) : DisplayConduit {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => read(e);
    }

    private class Exclusive(Channels channels) : DisplayConduit {
        protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => channels.Box.Iter(draw => draw(e));
        protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => channels.Zoom.Iter(draw => draw(e));
        protected override void ObjectCulling(CullObjectEventArgs e) => channels.Cull.Iter(draw => draw(e));
        protected override void PreDrawObject(DrawObjectEventArgs e) => channels.Object.Iter(draw => draw(e));
        protected override void PreDrawObjects(DrawEventArgs e) => channels.Before.Iter(draw => draw(e));
        protected override void PostDrawObjects(DrawEventArgs e) => channels.After.Iter(draw => draw(e));
        protected override void DrawForeground(DrawEventArgs e) => channels.Foreground.Iter(draw => draw(e));
        protected override void DrawOverlay(DrawEventArgs e) => channels.Overlay.Iter(draw => draw(e));
    }

    private sealed class ExclusivePixels(Channels channels, Action<PostProcessFrameBufferEventArgs> read) : Exclusive(channels) {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => read(e);
    }
}
