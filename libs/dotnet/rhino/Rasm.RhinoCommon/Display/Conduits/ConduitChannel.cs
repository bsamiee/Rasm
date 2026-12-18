using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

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

    // --- [HOSTS]

    internal static unsafe IO<Seq<DisplayConduit>> CompileAll(
        Seq<ConduitChannel> channels,
        ObjectScope scope,
        bool exclusive,
        bool extents,
        Func<Guid, uint, ActiveSpace, bool> contains,
        Func<RhinoViewport, Option<uint>, bool> shows,
        IO<Unit> redrawn) {
        static IO<Unit> SubscribeTransparent(Func<RhinoViewport, Option<uint>, bool> active, Action<DrawEventArgs> draw)
            => HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h)
                .Choose(args => Conversions.Present(active(args.Viewport, Conversions.Serial(args.RhinoDoc)), args))
                .Subscribe(args => ConduitSafe.Run(() => draw(args), nameof(DisplayPipeline.PreDrawTransparentObjects)));

        static Seq<DisplayConduit> BuildConduits(HookPlan plan, bool isExclusive) {
            static Func<CullObjectEventArgs, bool> CombineOr(Seq<Func<CullObjectEventArgs, bool>> predicates) {
                if (predicates.Count is 1)
                    return predicates[0];
                Func<CullObjectEventArgs, bool>[] array = [.. predicates];
                return args => {
                    for (int index = 0; index < array.Length; index++)
                        if (array[index](args))
                            return true;
                    return false;
                };
            }

            static Func<DrawObjectEventArgs, bool> CombineAnd(Seq<Func<DrawObjectEventArgs, bool>> predicates) {
                if (predicates.Count is 1)
                    return predicates[0];
                Func<DrawObjectEventArgs, bool>[] array = [.. predicates];
                return args => {
                    for (int index = 0; index < array.Length; index++)
                        if (!array[index](args))
                            return false;
                    return true;
                };
            }

            HookMask mask = (!plan.Bounds.IsEmpty ? HookMask.Bounds : HookMask.None)
                | (!plan.ZoomExtents.IsEmpty ? HookMask.ZoomExtents : HookMask.None)
                | (!plan.Culling.IsEmpty ? HookMask.Culling : HookMask.None)
                | (!plan.BeforeObjects.IsEmpty ? HookMask.BeforeObjects : HookMask.None)
                | (!plan.BeforeObject.IsEmpty ? HookMask.BeforeObject : HookMask.None)
                | (!plan.PostDrawObjects.IsEmpty ? HookMask.AfterObjects : HookMask.None)
                | (!plan.Foreground.IsEmpty ? HookMask.Foreground : HookMask.None)
                | (!plan.Overlay.IsEmpty ? HookMask.Overlay : HookMask.None)
                | (!plan.Pixels.IsEmpty ? HookMask.Pixels : HookMask.None);

            if (mask is HookMask.None)
                return [];

            Action<CalculateBoundingBoxEventArgs>? bounds = !plan.Bounds.IsEmpty ? ComposeActions(plan.Bounds) : null;
            Action<CalculateBoundingBoxEventArgs>? zoom = !plan.ZoomExtents.IsEmpty ? ComposeActions(plan.ZoomExtents) : null;
            Func<CullObjectEventArgs, bool>? cull = !plan.Culling.IsEmpty ? CombineOr(plan.Culling) : null;
            Action<DrawEventArgs>? preObjects = !plan.BeforeObjects.IsEmpty ? ComposeActions(plan.BeforeObjects) : null;
            Func<DrawObjectEventArgs, bool>? preObject = !plan.BeforeObject.IsEmpty ? CombineAnd(plan.BeforeObject) : null;
            Action<DrawEventArgs>? postObjects = !plan.PostDrawObjects.IsEmpty ? ComposeActions(plan.PostDrawObjects) : null;
            Action<DrawEventArgs>? foreground = !plan.Foreground.IsEmpty ? ComposeActions(plan.Foreground) : null;
            Action<DrawEventArgs>? overlay = !plan.Overlay.IsEmpty ? ComposeActions(plan.Overlay) : null;

            DisplayConduit? exact = mask switch {
                HookMask.Bounds => new BoundsConduit(bounds!),
                HookMask.ZoomExtents => new ZoomExtentsConduit(zoom!),
                HookMask.Culling => new CullingConduit(cull!),
                HookMask.BeforeObjects => new BeforeObjectsConduit(preObjects!),
                HookMask.BeforeObject => new BeforeObjectConduit(preObject!),
                HookMask.AfterObjects => new AfterObjectsConduit(postObjects!),
                HookMask.Foreground => new ForegroundConduit(foreground!),
                HookMask.Overlay => new OverlayOnlyConduit(overlay!),
                HookMask.Pixels => new PixelsConduit([.. plan.Pixels]),
                HookMask.Foreground | HookMask.Overlay => new ForegroundOverlayConduit(foreground!, overlay!),
                HookMask.AfterObjects | HookMask.Foreground | HookMask.Overlay => new AfterForegroundOverlayConduit(postObjects!, foreground!, overlay!),
                HookMask.Bounds | HookMask.ZoomExtents => new BoundsZoomConduit(bounds!, zoom!),
                HookMask.Bounds | HookMask.BeforeObjects => new BoundsBeforeObjectsConduit(bounds!, preObjects!),
                HookMask.Bounds | HookMask.AfterObjects => new BoundsAfterObjectsConduit(bounds!, postObjects!),
                HookMask.Bounds | HookMask.Foreground => new BoundsForegroundConduit(bounds!, foreground!),
                HookMask.Bounds | HookMask.Overlay => new BoundsOverlayOnlyConduit(bounds!, overlay!),
                HookMask.Bounds | HookMask.Foreground | HookMask.Overlay => new BoundsForegroundOverlayConduit(bounds!, foreground!, overlay!),
                HookMask.Bounds | HookMask.AfterObjects | HookMask.Foreground => new BoundsAfterForegroundConduit(bounds!, postObjects!, foreground!),
                HookMask.Bounds | HookMask.ZoomExtents | HookMask.AfterObjects => new BoundsZoomAfterObjectsConduit(bounds!, zoom!, postObjects!),
                HookMask.Bounds | HookMask.ZoomExtents | HookMask.Foreground => new BoundsZoomForegroundConduit(bounds!, zoom!, foreground!),
                HookMask.Bounds | HookMask.ZoomExtents | HookMask.Foreground | HookMask.Overlay => new BoundsZoomForegroundOverlayConduit(bounds!, zoom!, foreground!, overlay!),
                _ => null,
            };
            if (exact is not null)
                return Seq(exact);

            const HookMask DrawBoundsMask = HookMask.Bounds | HookMask.BeforeObjects | HookMask.AfterObjects | HookMask.Foreground | HookMask.Overlay;
            if (isExclusive && (mask & ~(DrawBoundsMask | HookMask.ZoomExtents)) is HookMask.None)
                return Seq<DisplayConduit>(mask.HasFlag(HookMask.ZoomExtents)
                    ? new DrawBoundsZoomConduit(bounds, zoom, preObjects, postObjects, foreground, overlay)
                    : new DrawBoundsConduit(bounds, preObjects, postObjects, foreground, overlay));

            Seq<DisplayConduit> built = [];
            if (bounds is not null && zoom is not null)
                built = built.Add(new BoundsZoomConduit(bounds, zoom));
            else if (bounds is not null)
                built = built.Add(new BoundsConduit(bounds));
            else if (zoom is not null)
                built = built.Add(new ZoomExtentsConduit(zoom));

            if (cull is not null)
                built = built.Add(new CullingConduit(cull));
            if (preObjects is not null)
                built = built.Add(new BeforeObjectsConduit(preObjects));
            if (preObject is not null)
                built = built.Add(new BeforeObjectConduit(preObject));
            if (postObjects is not null)
                built = built.Add(new AfterObjectsConduit(postObjects));

            if (foreground is not null && overlay is not null)
                built = built.Add(new ForegroundOverlayConduit(foreground, overlay));
            else if (foreground is not null)
                built = built.Add(new ForegroundConduit(foreground));
            else if (overlay is not null)
                built = built.Add(new OverlayOnlyConduit(overlay));

            if (!plan.Pixels.IsEmpty)
                built = built.Add(new PixelsConduit([.. plan.Pixels]));
            return built.Strict();
        }

        return from drawnFigures in toSeq(channels.Index())
               .Choose(static row => row.Item is Figures figures ? Some((row.Index, Figures: figures)) : None)
               .MapM(row =>
                   from draw in Figure.Drawn(row.Figures.Shown)
                   from changed in HostEvent.Of(row.Figures.Shown).Within(_ => redrawn)
                   select (row.Index, Draw: draw))
               .Map(static rows => toHashMap(rows))
               let plan = toSeq(channels.Index()).Fold(new HookPlan(), (held, row) => row.Item switch {
                   Bounds bounds => bounds.ZoomExtents
                       ? held with { ZoomExtents = held.ZoomExtents.Add(args => bounds.Box(args).Iter(args.IncludeBoundingBox)) }
                       : held with { Bounds = held.Bounds.Add(args => bounds.Box(args).Iter(args.IncludeBoundingBox)) },
                   Culling culling => held with {
                       Culling = held.Culling.Add(scope.NeedsManagedSelectionCheck
                           ? args => scope.Accepts(args.RhinoObject) && culling.Culled(args)
                           : culling.Culled),
                   },
                   FrameStart start => held with { Starts = held.Starts.Add(start.Draw) },
                   BeforeObject before => held with {
                       BeforeObject = held.BeforeObject.Add(scope.NeedsManagedSelectionCheck
                           ? args => !scope.Accepts(args.RhinoObject) || before.Draws(args)
                           : before.Draws),
                   },
                   AfterObject after => held with { AfterObjects = held.AfterObjects.Add(after.Draw) },
                   Drawn drawn => held.AddStage(drawn.Stage, drawn.Draw, drawn.IncludeInCapture),
                   Figures figures => drawnFigures.Find(row.Index).Match(
                       Some: drawn => {
                           Action<CalculateBoundingBoxEventArgs> includeBounds = args => Conversions.Present(drawn.Bounds()).Iter(args.IncludeBoundingBox);
                           HookPlan bounded = figures.ZoomExtents || extents
                               ? held with { Bounds = held.Bounds.Add(includeBounds), ZoomExtents = held.ZoomExtents.Add(includeBounds) }
                               : held with { Bounds = held.Bounds.Add(includeBounds) };
                           return bounded.AddStage(figures.Stage, args => drawn.Draw(args.Display), figures.IncludeInCapture);
                       },
                       None: () => held),
                   Pixels pixels => held with { Pixels = held.Pixels.Add(pixels) },
                   Widget => held,
               })
               from starts in plan.Starts.IsEmpty
                   ? unitIO
                   : IO.lift(static () => Native.Available).Bind(available => {
                       FrameStartHandler handler = new(contains, ComposeActions(plan.Starts));
                       return available
                           ? Native.Register(nameof(FrameStart), handler, static (session, context, handle) =>
                                   HostNative.rhino_frame_start_add(session, new() { @on = &Beginning, released = &Native.Released, context = context }, handle))
                               .Map(unit)
                           : HostEvent.Of<InitFrameBufferEventArgs>(
                                   static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h)
                               .Subscribe(args => ConduitSafe.Run(() => BeginManaged(handler, args), nameof(FrameStart)));
                   })
               from transparent in plan.BeforeTransparent.IsEmpty
                   ? unitIO
                   : SubscribeTransparent(shows, ComposeActions(plan.BeforeTransparent))
               from afterObject in plan.AfterObjects.IsEmpty
                   ? unitIO
                   : IO.lift(() => (Predicate: scope.Compile(), Frame: new FrameScope(shows), Draw: ComposeActions(plan.AfterObjects))).Bind(held =>
                       HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.PreDrawObjects += h, static h => DisplayPipeline.PreDrawObjects -= h)
                           .Subscribe(args => held.Frame.Open(args.Viewport, Conversions.Serial(args.RhinoDoc)))
                       >> HostEvent.Of<DrawObjectEventArgs>(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h)
                           .Choose(args => Conversions.Present(
                               held.Frame.Shows(args.Viewport, Conversions.Serial(args.RhinoDoc)) && args.RhinoObject is { } drawn && held.Predicate(drawn), args))
                           .Subscribe(args => ConduitSafe.Run(() => held.Draw(args), nameof(DisplayPipeline.PostDrawObject))))
               select BuildConduits(plan, exclusive);
    }

    private static Action<TArgs> ComposeActions<TArgs>(Seq<Action<TArgs>> actions) where TArgs : allows ref struct {
        if (actions.Count is 1)
            return actions[0];
        Action<TArgs>[] array = [.. actions];
        return args => {
            for (int index = 0; index < array.Length; index++)
                array[index](args);
        };
    }

    private static unsafe void BeginManaged(FrameStartHandler held, InitFrameBufferEventArgs args) {
        RhinoViewport viewport = Native.Pipeline(ManagedPipeline(args)).Viewport;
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

    // --- [PLAN]

    [Flags]
    private enum HookMask {
        None = 0,
        Bounds = 1 << 0,
        ZoomExtents = 1 << 1,
        Culling = 1 << 2,
        BeforeObjects = 1 << 3,
        BeforeObject = 1 << 4,
        AfterObjects = 1 << 5,
        Foreground = 1 << 6,
        Overlay = 1 << 7,
        Pixels = 1 << 8,
    }

    private sealed record HookPlan {
        public Seq<Action<CalculateBoundingBoxEventArgs>> Bounds { get; init; }
        public Seq<Action<CalculateBoundingBoxEventArgs>> ZoomExtents { get; init; }
        public Seq<Func<CullObjectEventArgs, bool>> Culling { get; init; }
        public Seq<Action<FrameStartContext>> Starts { get; init; }
        public Seq<Action<DrawEventArgs>> BeforeObjects { get; init; }
        public Seq<Action<DrawEventArgs>> BeforeTransparent { get; init; }
        public Seq<Func<DrawObjectEventArgs, bool>> BeforeObject { get; init; }
        public Seq<Action<DrawObjectEventArgs>> AfterObjects { get; init; }
        public Seq<Action<DrawEventArgs>> PostDrawObjects { get; init; }
        public Seq<Action<DrawEventArgs>> Foreground { get; init; }
        public Seq<Action<DrawEventArgs>> Overlay { get; init; }
        public Seq<Pixels> Pixels { get; init; }

        public HookPlan AddStage(FrameStage stage, Action<DrawEventArgs> draw, bool includeInCapture)
            => stage.Map<Func<HookPlan>>(
                beforeObjects: () => this with { BeforeObjects = BeforeObjects.Add(draw) },
                beforeTransparentObjects: () => this with { BeforeTransparent = BeforeTransparent.Add(draw) },
                afterObjects: () => this with { PostDrawObjects = PostDrawObjects.Add(draw) },
                foreground: () => this with {
                    Foreground = Foreground.Add(includeInCapture ? draw : args => {
                        if (!FrameStage.Completes(args.Display))
                            draw(args);
                    }),
                },
                overlay: () => this with {
                    Foreground = includeInCapture
                        ? Foreground.Add(args => {
                            if (FrameStage.Completes(args.Display))
                                draw(args);
                        })
                        : Foreground,
                    Overlay = Overlay.Add(args => {
                        if (!FrameStage.Completes(args.Display))
                            draw(args);
                    }),
                })();
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file static class ConduitSafe {
    public static void Run(Action call, string operation)
        => _ = Try.lift(call).Run().IfFail(error => Session.Failed(error, operation));

    public static bool RunBool(Func<bool> call, bool fallback, string operation)
        => Try.lift(call).Run().IfFail(error => Session.Failed(error, operation).Return(fallback));
}

file sealed class FrameScope(Func<RhinoViewport, Option<uint>, bool> shows) {
    private (uint Document, Guid Viewport, bool Shown) _drawing;

    public void Open(RhinoViewport viewport, Option<uint> docSerial)
        => _drawing = (DocumentOf(viewport, docSerial), viewport.Id, shows(viewport, docSerial));

    public bool Shows(RhinoViewport viewport, Option<uint> docSerial) {
        uint doc = DocumentOf(viewport, docSerial);
        Guid id = viewport.Id;
        _drawing = _drawing.Document == doc && _drawing.Viewport == id ? _drawing : (doc, id, shows(viewport, docSerial));
        return _drawing.Shown;
    }

    private static uint DocumentOf(RhinoViewport viewport, Option<uint> docSerial)
        => docSerial.IfNone(() => viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u);
}

file sealed class BoundsConduit(Action<CalculateBoundingBoxEventArgs> bounds) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
}

file sealed class ZoomExtentsConduit(Action<CalculateBoundingBoxEventArgs> zoom) : DisplayConduit {
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
}

file sealed class BoundsZoomConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<CalculateBoundingBoxEventArgs> zoom) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
}

file sealed class CullingConduit(Func<CullObjectEventArgs, bool> culled) : DisplayConduit {
    protected override void ObjectCulling(CullObjectEventArgs e) => e.CullObject |= ConduitSafe.RunBool(() => culled(e), fallback: false, nameof(ObjectCulling));
}

file sealed class BeforeObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PreDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(PreDrawObjects));
}

file sealed class BeforeObjectConduit(Func<DrawObjectEventArgs, bool> draws) : DisplayConduit {
    protected override void PreDrawObject(DrawObjectEventArgs e) => e.DrawObject &= ConduitSafe.RunBool(() => draws(e), fallback: true, nameof(PreDrawObject));
}

file sealed class AfterObjectsConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void PostDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(PostDrawObjects));
}

file sealed class ForegroundConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(DrawForeground));
}

file sealed class OverlayOnlyConduit(Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(DrawOverlay));
}

file sealed class ForegroundOverlayConduit(Action<DrawEventArgs> foreground, Action<DrawEventArgs> overlay) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
}

file sealed class AfterForegroundOverlayConduit(Action<DrawEventArgs> after, Action<DrawEventArgs> foreground, Action<DrawEventArgs> overlay) : DisplayConduit {
    protected override void PostDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => after(e), nameof(PostDrawObjects));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
}

file sealed class BoundsBeforeObjectsConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void PreDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(PreDrawObjects));
}

file sealed class BoundsAfterObjectsConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void PostDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(PostDrawObjects));
}

file sealed class BoundsForegroundConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(DrawForeground));
}

file sealed class BoundsOverlayOnlyConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(DrawOverlay));
}

file sealed class BoundsForegroundOverlayConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> foreground, Action<DrawEventArgs> overlay) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
}

file sealed class BoundsAfterForegroundConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<DrawEventArgs> after, Action<DrawEventArgs> foreground) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void PostDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => after(e), nameof(PostDrawObjects));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
}

file sealed class BoundsZoomAfterObjectsConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<CalculateBoundingBoxEventArgs> zoom, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
    protected override void PostDrawObjects(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(PostDrawObjects));
}

file sealed class BoundsZoomForegroundConduit(Action<CalculateBoundingBoxEventArgs> bounds, Action<CalculateBoundingBoxEventArgs> zoom, Action<DrawEventArgs> draw) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => draw(e), nameof(DrawForeground));
}

file sealed class BoundsZoomForegroundOverlayConduit(
    Action<CalculateBoundingBoxEventArgs> bounds, Action<CalculateBoundingBoxEventArgs> zoom, Action<DrawEventArgs> foreground, Action<DrawEventArgs> overlay) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
    protected override void DrawForeground(DrawEventArgs e) => ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    protected override void DrawOverlay(DrawEventArgs e) => ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
}

file sealed class DrawBoundsConduit(
    Action<CalculateBoundingBoxEventArgs>? bounds,
    Action<DrawEventArgs>? preObjects,
    Action<DrawEventArgs>? postObjects,
    Action<DrawEventArgs>? foreground,
    Action<DrawEventArgs>? overlay) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) {
        if (bounds is not null)
            ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    }

    protected override void PreDrawObjects(DrawEventArgs e) {
        if (preObjects is not null)
            ConduitSafe.Run(() => preObjects(e), nameof(PreDrawObjects));
    }

    protected override void PostDrawObjects(DrawEventArgs e) {
        if (postObjects is not null)
            ConduitSafe.Run(() => postObjects(e), nameof(PostDrawObjects));
    }

    protected override void DrawForeground(DrawEventArgs e) {
        if (foreground is not null)
            ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    }

    protected override void DrawOverlay(DrawEventArgs e) {
        if (overlay is not null)
            ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
    }
}

file sealed class DrawBoundsZoomConduit(
    Action<CalculateBoundingBoxEventArgs>? bounds,
    Action<CalculateBoundingBoxEventArgs>? zoom,
    Action<DrawEventArgs>? preObjects,
    Action<DrawEventArgs>? postObjects,
    Action<DrawEventArgs>? foreground,
    Action<DrawEventArgs>? overlay) : DisplayConduit {
    protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) {
        if (bounds is not null)
            ConduitSafe.Run(() => bounds(e), nameof(CalculateBoundingBox));
    }

    protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) {
        if (zoom is not null)
            ConduitSafe.Run(() => zoom(e), nameof(CalculateBoundingBoxZoomExtents));
    }

    protected override void PreDrawObjects(DrawEventArgs e) {
        if (preObjects is not null)
            ConduitSafe.Run(() => preObjects(e), nameof(PreDrawObjects));
    }

    protected override void PostDrawObjects(DrawEventArgs e) {
        if (postObjects is not null)
            ConduitSafe.Run(() => postObjects(e), nameof(PostDrawObjects));
    }

    protected override void DrawForeground(DrawEventArgs e) {
        if (foreground is not null)
            ConduitSafe.Run(() => foreground(e), nameof(DrawForeground));
    }

    protected override void DrawOverlay(DrawEventArgs e) {
        if (overlay is not null)
            ConduitSafe.Run(() => overlay(e), nameof(DrawOverlay));
    }
}

file sealed class PixelsConduit(ImmutableArray<ConduitChannel.Pixels> channels) : DisplayConduit {
    private byte[] _frame = [];

    protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) {
        Size size = e.FrameBufferSize;
        _ = PixelExtent.Validated(size.Width, size.Height)
            .Bind(Fin<Unit> (extent) => {
                int stride = extent.Width * DisplayPixelFormat.Bgra8.Layout.GetBytesPerPixel();
                int length = stride * extent.Height;
                _frame = length > _frame.Length ? GC.AllocateUninitializedArray<byte>(length) : _frame;
                for (int index = 0; index < channels.Length; index++) {
                    ConduitChannel.Pixels channel = channels[index];
                    Fin<Unit> step = Fault.Unless(e.TryCopyFrameBuffer(_frame, channel.BottomUp ? -stride : stride, channel.Alpha), RhinoReason.Declined, extent)
                        .Bind(_ => Try.lift(() => channel.Read(e.Viewport, new PixelView(extent, stride, DisplayPixelFormat.Bgra8, _frame.AsSpan(0, length), channel.BottomUp))).Run());
                    if (step.IsFail)
                        return step;
                }

                return unit;
            })
            .IfFail(static error => Session.Failed(error, nameof(PostProcessFrameBuffer)));
    }

    protected override void OnEnable(bool enable) => _frame = enable ? _frame : [];
}
