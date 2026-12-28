using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ConduitHandlers {
    private readonly ViewConduit _owner;
    private readonly FigureScene _scene;
    private readonly Func<Guid, bool> _bound;
    private readonly DisplayConduit _conduit;
    private readonly Seq<Action<DrawObjectEventArgs>> _before;
    private readonly Seq<Action<DrawObjectEventArgs>> _after;

    internal ConduitHandlers(ViewConduit owner, FigureScene scene, Func<Guid, bool> bound) {
        (_owner, _scene, _bound) = (owner, scene, bound);
        (_before, _after) = (Halved(owner.PreDrawObject), Halved(owner.PostDrawObject));
        _conduit = (owner.ObjectCulling.IsEmpty && _before.IsEmpty, owner.PostProcessFrameBuffer.IsEmpty) switch {
            (true, true) => new Frames(this),
            (false, true) => new Objects(this),
            (true, false) => new Pixels(this),
            (false, false) => new ObjectsAndPixels(this),
        };
    }

    internal bool Draws => _scene.Draws || _conduit is Objects or Pixels;

    // --- [REGISTRATION]

    internal IO<Unit> Observed
        => HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.PreDrawTransparentObjects += h, static h => DisplayPipeline.PreDrawTransparentObjects -= h)
                .Choose(args => Conversions.Present(Reaches(args), args)).Subscribe(args => Draw(args, FigureStage.BeforeTransparentObjects))
            >> when(!_after.IsEmpty, IO.lift(_owner.Scope.Compile).Bind(matches =>
                HostEvent.Of<DrawObjectEventArgs>(static h => DisplayPipeline.PostDrawObject += h, static h => DisplayPipeline.PostDrawObject -= h)
                    .Choose(args => Conversions.Present(Reaches(args) && args.RhinoObject is { } subject && matches(subject), args))
                    .Subscribe(args => Run(_after, args, nameof(ViewConduit.PostDrawObject))))).As()
            >> _owner.Background.Traverse(Filled).As().Map(unit);

    internal Unit Attach(Option<Seq<ViewportRef>> views) {
        ignore(Detach());
        _conduit.SpaceFilter = _owner.Space;
        _owner.Scope.ApplyTo(_conduit);
        Action<RhinoViewport> bind = _owner.Presence is ConduitPresence.Exclusive ? _conduit.ExclusiveBind : _conduit.Bind;
        views.Iter(rows => rows.Iter(row => bind(row.Viewport)));
        _conduit.Enabled = Draws && views.ForAll(static rows => !rows.IsEmpty);
        return unit;
    }

    internal Unit Detach() {
        _conduit.Enabled = false;
        _conduit.UnbindAll();
        return unit;
    }

    // --- [REACH]

    private bool Owns(DrawEventArgs args)
        => (args.RhinoDoc is not { } shown || shown.RuntimeSerialNumber == _owner.Document.RuntimeSerialNumber)
            && (_owner.Presence is not ConduitPresence.LiveOnly || !args.Display.IsCapturing);

    private bool Reaches(DrawEventArgs args) => args.Viewport is { } viewport ? Reaches(viewport.Id, SpaceOf(viewport)) : _owner is { Views.IsEmpty: true, Space: ActiveSpace.None };

    private bool Reaches(Guid viewport, ActiveSpace space) => (_owner.Space is ActiveSpace.None || _owner.Space == space) && _bound(viewport);

    private static ActiveSpace SpaceOf(RhinoViewport viewport) => viewport.ViewportType is ViewportType.PageViewMainViewport ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace;

    private bool Selects(RhinoObject subject) => _owner.Scope.Selection is not SelectionFilter.Unselected || _owner.Scope.MatchesSelection(subject);

    // --- [DRAWING]

    private void Draw(DrawEventArgs args, params ReadOnlySpan<FigureStage> stages) {
        if (_scene.Draws && Owns(args))
            _scene.Draw(args.Display, stages);
    }

    private void Include(CalculateBoundingBoxEventArgs args) => Conversions.Present(Owns(args) ? _scene.Bounds : BoundingBox.Empty).Iter(args.IncludeBoundingBox);

    private void Run<T>(Seq<Action<T>> handlers, T args, string stage) where T : DrawEventArgs {
        if (!handlers.IsEmpty && Owns(args))
            handlers.Iter(handler => ignore(Try.lift(() => handler(args)).Run().IfFail(error => Session.Failed(error, stage))));
    }

    private Seq<Action<DrawObjectEventArgs>> Halved(Seq<Action<DrawObjectEventArgs>> handlers) {
        DrawState half = new() { Side = _owner.Side };
        return half.Side.IsNone ? handlers : handlers.Map(handler => act((DrawObjectEventArgs args) =>
            ignore(half.Around(_ => Try.lift(() => handler(args)).Run())(args.Display).ThrowIfFail()))).Strict();
    }

    // --- [BACKGROUND]

    private unsafe IO<Unit> Filled(Func<Guid, ActiveSpace, Option<(Color TopLeft, Color BottomLeft, Color TopRight, Color BottomRight)>> fill) {
        Option<(Color TopLeft, Color BottomLeft, Color TopRight, Color BottomRight)> Colors(uint document, Guid viewport, ActiveSpace space)
            => document == _owner.Document.RuntimeSerialNumber && Reaches(viewport, space)
                ? Try.lift(() => fill(viewport, space)).Run().IfFail(static error => Session.Failed(error, nameof(ViewConduit.Background)).Return(Option<(Color, Color, Color, Color)>.None))
                : None;

        Action<rhino_frame_start> start = frame => Colors(frame.document, frame.viewport, frame.page_space ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace)
            .Iter(colors => *frame.fill = new() {
                top_left = Native.Argb(colors.TopLeft), bottom_left = Native.Argb(colors.BottomLeft),
                top_right = Native.Argb(colors.TopRight), bottom_right = Native.Argb(colors.BottomRight), set = true,
            });
        return _owner.Presence is not ConduitPresence.LiveOnly && Native.Available
            ? Native.Register(nameof(ViewConduit.Background), start, static (session, context, handle) =>
                HostNative.rhino_frame_start_add(session, new() { @on = &Begin, released = &Native.Released, context = context }, handle)).Map(unit)
            : HostEvent.Of<InitFrameBufferEventArgs>(static h => DisplayPipeline.InitFrameBuffer += h, static h => DisplayPipeline.InitFrameBuffer -= h)
                .Choose(args => Optional(Native.Pipeline(ManagedPipeline(args))).Filter(pipeline => _owner.Presence is not ConduitPresence.LiveOnly || !pipeline.IsCapturing)
                    .Bind(static pipeline => Optional(pipeline.Viewport)).Bind(viewport => Colors(viewport.ParentView?.Document?.RuntimeSerialNumber ?? 0u, viewport.Id, SpaceOf(viewport)))
                    .Map(colors => (Args: args, Colors: colors)))
                .Subscribe(static filled => filled.Args.SetFill(filled.Colors.TopLeft, filled.Colors.BottomLeft, filled.Colors.TopRight, filled.Colors.BottomRight));
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pDisplayPipeline")]
    private static extern ref nint ManagedPipeline(InitFrameBufferEventArgs args);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status Begin(void* context, rhino_frame_start* frame)
        => Native.Dispatch<Action<rhino_frame_start>>(context, start => {
            start(*frame);
            return rhino_status.done;
        });

    // --- [CONDUITS]

    private class Frames(ConduitHandlers handlers) : DisplayConduit {
        protected ConduitHandlers Handlers { get; } = handlers;

        protected override void CalculateBoundingBox(CalculateBoundingBoxEventArgs e) => Handlers.Include(e);
        protected override void CalculateBoundingBoxZoomExtents(CalculateBoundingBoxEventArgs e) => (Handlers._owner.ZoomExtents ? Handlers : null)?.Include(e);
        protected override void PreDrawObjects(DrawEventArgs e)
            => Handlers.Draw(e, Handlers._owner.Presence is ConduitPresence.Exclusive ? [FigureStage.BeforeObjects, FigureStage.BeforeTransparentObjects] : [FigureStage.BeforeObjects]);
        protected override void PostDrawObjects(DrawEventArgs e) => Handlers.Draw(e, FigureStage.AfterObjects);
        protected override void DrawForeground(DrawEventArgs e) => Handlers.Draw(e, e.Display.IsCapturing ? [FigureStage.Foreground, FigureStage.Overlay] : [FigureStage.Foreground]);
        protected override void DrawOverlay(DrawEventArgs e) => Handlers.Draw(e, e.Display.IsCapturing ? [] : [FigureStage.Overlay]);
    }

    private class Objects(ConduitHandlers handlers) : Frames(handlers) {
        protected override void ObjectCulling(CullObjectEventArgs e) => Handlers.Run(Handlers.Selects(e.RhinoObject) ? Handlers._owner.ObjectCulling : [], e, nameof(ObjectCulling));
        protected override void PreDrawObject(DrawObjectEventArgs e) => Handlers.Run(Handlers.Selects(e.RhinoObject) ? Handlers._before : [], e, nameof(PreDrawObject));
    }

    private sealed class Pixels(ConduitHandlers handlers) : Frames(handlers) {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => Handlers.Run(Handlers._owner.PostProcessFrameBuffer, e, nameof(PostProcessFrameBuffer));
    }

    private sealed class ObjectsAndPixels(ConduitHandlers handlers) : Objects(handlers) {
        protected override void PostProcessFrameBuffer(PostProcessFrameBufferEventArgs e) => Handlers.Run(Handlers._owner.PostProcessFrameBuffer, e, nameof(PostProcessFrameBuffer));
    }
}
