using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ConduitPresence {
    Shared,
    LiveOnly,
    Exclusive,
}

public sealed record ViewConduit(RhinoDoc Document) {
    public Atom<Seq<Graphic>> Graphics { get; init; } = Atom(Seq<Graphic>());
    public Atom<Seq<ObjectLook>> Looks { get; init; } = Atom(Seq<ObjectLook>());
    public Option<(Atom<ViewLine> Line, bool Opposite)> Side { get; init; }

    public Seq<ViewportSet> Views { get; init; }
    public ActiveSpace Space { get; init; }
    public ConduitPresence Presence { get; init; }
    public bool ZoomExtents { get; init; }

    public Option<(DisplayPipelineAttributes.LightingSchema Scheme, Seq<Light> Lights)> Lighting { get; init; }
    public Seq<Plane> ClippingPlanes { get; init; }
    public Option<Interval> DepthRange { get; init; }
    public Option<Func<Guid, ActiveSpace, Option<(Color TopLeft, Color BottomLeft, Color TopRight, Color BottomRight)>>> Background { get; init; }
    public Seq<Action<PostProcessFrameBufferEventArgs>> PostProcessFrameBuffer { get; init; }

    public ObjectScope Scope { get; init; } = new();
    public Seq<Action<CullObjectEventArgs>> ObjectCulling { get; init; }
    public Seq<Action<DrawObjectEventArgs>> PreDrawObject { get; init; }
    public Seq<Action<DrawObjectEventArgs>> PostDrawObject { get; init; }

    private Seq<Graphic> Managed => Graphics.Value.Filter(static graphic => graphic.Hosted.IsNone).Strict() switch {
        { IsEmpty: false } rows when Side.IsSome => [new Graphic.Held(new DrawState { Side = Side }, rows)],
        var rows => rows,
    };

    private Seq<ViewportSet> Bound => Views.IsEmpty && Presence is ConduitPresence.Exclusive ? [new ViewportSet.Every(ViewTypeFilter.All, Details: true)] : Views;

    // --- [LIFECYCLE]

    public IO<Unit> Enable(Option<Redraw> redraw = default)
        => Side.IsSome && !Native.Available ? IO.fail<Unit>(Native.Unavailable)
            : Document.Follow(IO.env.Bind(scope => new Registration(this, redraw.IfNone(static () => new Redraw.AllViews(Deferred: true)), scope).Open())).Map(unit).OnMainThread;

    private sealed record Attachment(Option<HashMap<Guid, (uint View, Option<uint> Detail)>> Views, Seq<rhino_handle> Lists, Seq<ObjectLook> Looks, bool Draws);

    private sealed class Registration(ViewConduit owner, Redraw redraw, EnvIO scope) {
        private readonly Atom<Option<Attachment>> _attached = Atom(Option<Attachment>.None);
        private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _hosts = Ref(Option<Owned<Seq<rhino_handle>>>.None);

        internal IO<Unit> Open()
            => from scene in GraphicScene.Open(owner.Managed)
               let handlers = new ConduitHandlers(owner, scene, viewport => _attached.Value.Exists(held => held.Views.ForAll(views => views.ContainsKey(viewport))))
               from released in Scopes.Released(IO.lift(handlers.Detach).OnMainThread)
               from observed in handlers.Observed
               from attached in Refresh(handlers)
               from drawn in HostEvent.Of(owner.Graphics).Within(_ => Redrawn(scene.Update(owner.Managed) >> Refresh(handlers)))
               from looked in HostEvent.Of(owner.Looks).Within(_ => Refresh(handlers))
               from restyled in (DocumentEvents.SelectionChanged.In(owner.Document).Choose(_ => owner.Looking(static held => held.Selection is not SelectionFilter.Any))
                   + DocumentEvents.BlocksChanged.In(owner.Document).Choose(_ => owner.Looking(static held => !held.Objects.IsEmpty))).PerTurn().Within(_ => Refresh(handlers, again: true))
               from viewed in when(!owner.Bound.IsEmpty, Changes(owner.Document).PerTurn().Within(_ => Refresh(handlers))).As()
               from split in owner.Side.Traverse(side => HostEvent.Of(side.Line).PerTurn().Within(_ => Redrawn(Split(side)))).As()
               select unit;

        private IO<Unit> Refresh(ConduitHandlers handlers, bool again = false)
            => (from views in owner.Resolved(_attached.Value.IsSome)
                let next = new Attachment(views.Map(static rows => toHashMap(rows.Map(static row =>
                        (row.Id, (row.View.RuntimeSerialNumber, row.Detail.Map(static detail => detail.RuntimeSerialNumber)))))),
                    owner.Graphics.Value.Choose(static graphic => graphic.Hosted).Strict(), owner.Looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict(), handlers.Draws)
                from attached in when(again || _attached.Value != Some(next), Redrawn(
                    Scopes.Replace(_hosts, owner.Hosts(next)).Scoped(Some(scope)) >> _attached.SwapIO(_ => Some(next)) >> IO.lift(() => handlers.Attach(views)))).As()
                select unit).Bracket().Uninterrupted;

        private IO<Unit> Redrawn(IO<Unit> change) => Commits.Drawn(owner.Document, redraw, change);

        private unsafe IO<Unit> Split((Atom<ViewLine> Line, bool Opposite) side)
            => _hosts.ValueIO.Bind(held => held.ToSeq().Bind(static hosts => hosts.Value).IterM(host => Native.Call<Unit>(side.Line.Value, (session, _) => {
                rhino_view_side row = side.Line.Value.Beside(side.Opposite);
                return HostNative.rhino_host_split(session, host, &row);
            })));
    }

    private Option<Unit> Looking(Func<ObjectScope, bool> follows) => Conversions.Present(Looks.Value.Exists(look => follows(look.Scope)), unit);

    // --- [VIEWPORTS]

    private IO<Option<Seq<ViewportRef>>> Resolved(bool again)
        => Bound.IsEmpty ? IO.pure(Option<Seq<ViewportRef>>.None)
            : Bound.Bind(static set => set is Seq<ViewportTarget> targets ? targets.Map<ViewportSet>(static target => target) : Seq(set))
                .MapM(set => again
                    ? Viewports.Resolve(Document, set) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<ViewportRef>()))
                    : Viewports.Resolve(Document, set))
                .Map(static sets => Some(toSeq(sets.Flatten().DistinctBy(static row => row.Id)).Strict()));

    private static HostEvent<Unit> Changes(RhinoDoc doc)
        => Viewports.Changed(doc).Signal()
            + (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectDeleted.In(doc)
                + DocumentEvents.ObjectUndeleted.In(doc) + DocumentEvents.ObjectPurged.In(doc))
                .Choose(static args => Conversions.Present(args.TheObject is DetailViewObject, unit))
            + DocumentEvents.ObjectReplaced.In(doc)
                .Choose(args => Conversions.Present(doc.Objects.FindId(args.Added.Id) is DetailViewObject
                    || RhinoObject.FromRuntimeSerialNumber(args.Deleted.RuntimeSerialNumber) is DetailViewObject, unit));

    // --- [HOSTS]

    private IO<Seq<rhino_handle>> Hosts(Attachment next) {
        bool acts = !next.Lists.IsEmpty || !next.Looks.IsEmpty || Lighting.IsSome || !ClippingPlanes.IsEmpty || DepthRange.IsSome;
        Seq<Guid> views = next.Views.Map(static held => toSeq(held.Keys)).IfNone([]).Strict();
        return !acts || (next.Views.IsSome && views.IsEmpty) ? IO.pure(Seq<rhino_handle>())
            : Native.Available ? Attached(next, views).Map(static host => Seq(host)) : IO.fail<Seq<rhino_handle>>(Native.Unavailable);
    }

    private unsafe IO<rhino_handle> Attached(Attachment next, Seq<Guid> views)
        => Native.Acquire(views, (session, attached) => {
            rhino_status status = ObjectLook.Rows(next.Looks, rows => {
                fixed (rhino_handle* lists = next.Lists.AsSpan())
                fixed (nint* lights = Lighting.Map(static held => DrawState.Pointers(held.Lights)).IfNone([]))
                fixed (Guid* viewports = views.AsSpan())
                fixed (Plane* cuts = ClippingPlanes.AsSpan())
                fixed (Interval* depth = DepthRange.ToSeq().AsSpan())
                fixed (rhino_view_side* side = Side.Map(static held => held.Line.Value.Beside(held.Opposite)).ToSeq().AsSpan())
                fixed (rhino_object_display_attributes* entries = rows) {
                    rhino_host host = new() {
                        kind = rhino_host_kind.conduit,
                        lists = lists,
                        list_count = (nuint)next.Lists.Count,
                        data = new() {
                            conduit = new() {
                                viewports = viewports,
                                viewport_count = (nuint)views.Count,
                                objects = entries,
                                object_count = (nuint)rows.Length,
                                clipping = cuts,
                                clipping_count = (nuint)ClippingPlanes.Count,
                                depth = depth,
                                side = side,
                                lights = (ON_Light**)lights,
                                light_count = (nuint)Lighting.Map(static held => held.Lights.Count).IfNone(0),
                                lighting = Lighting.Map(static held => held.Scheme).IfNone(default(DisplayPipelineAttributes.LightingSchema)),
                                document = Document.RuntimeSerialNumber,
                                space = Space,
                                flags = (ZoomExtents ? rhino_conduit_flags.extents : rhino_conduit_flags.none) | Presence switch {
                                    ConduitPresence.Shared => rhino_conduit_flags.none,
                                    ConduitPresence.LiveOnly => rhino_conduit_flags.live_only,
                                    ConduitPresence.Exclusive => rhino_conduit_flags.exclusive,
                                },
                            },
                        },
                    };
                    return HostNative.rhino_host_add(session, &host, attached);
                }
            });
            GC.KeepAlive(this);
            return status;
        });
}

internal sealed class ConduitHandlers {
    private readonly ViewConduit _owner;
    private readonly GraphicScene _scene;
    private readonly Func<Guid, bool> _bound;
    private readonly DisplayConduit _conduit;
    private readonly Seq<Action<DrawObjectEventArgs>> _before;
    private readonly Seq<Action<DrawObjectEventArgs>> _after;

    internal ConduitHandlers(ViewConduit owner, GraphicScene scene, Func<Guid, bool> bound) {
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
                .Choose(args => Conversions.Present(Reaches(args), args)).Subscribe(args => Draw(args, GraphicStage.BeforeTransparentObjects))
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

    private void Draw(DrawEventArgs args, params ReadOnlySpan<GraphicStage> stages) {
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
            => Handlers.Draw(e, Handlers._owner.Presence is ConduitPresence.Exclusive ? [GraphicStage.BeforeObjects, GraphicStage.BeforeTransparentObjects] : [GraphicStage.BeforeObjects]);
        protected override void PostDrawObjects(DrawEventArgs e) => Handlers.Draw(e, GraphicStage.AfterObjects);
        protected override void DrawForeground(DrawEventArgs e) => Handlers.Draw(e, e.Display.IsCapturing ? [GraphicStage.Foreground, GraphicStage.Overlay] : [GraphicStage.Foreground]);
        protected override void DrawOverlay(DrawEventArgs e) => Handlers.Draw(e, e.Display.IsCapturing ? [] : [GraphicStage.Overlay]);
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
