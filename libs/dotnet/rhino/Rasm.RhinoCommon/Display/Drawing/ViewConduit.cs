using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ConduitPresence {
    Shared,
    LiveOnly,
    Exclusive,
}

public sealed record ViewConduit(RhinoDoc Document) {
    public Atom<Seq<Figure>> Figures { get; init; } = Atom(Seq<Figure>());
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

    private Seq<Figure> Managed => Figures.Value.Filter(static figure => figure.Hosted.IsNone).Strict() switch {
        { IsEmpty: false } rows when Side.IsSome => [new Figure.Held(new DrawState { Side = Side }, rows)],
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
            => from scene in FigureScene.Open(owner.Managed)
               let handlers = new ConduitHandlers(owner, scene, viewport => _attached.Value.Exists(held => held.Views.ForAll(views => views.ContainsKey(viewport))))
               from released in Scopes.Released(IO.lift(handlers.Detach).OnMainThread)
               from observed in handlers.Observed
               from attached in Refresh(handlers)
               from drawn in HostEvent.Of(owner.Figures).Within(_ => Redrawn(scene.Update(owner.Managed) >> Refresh(handlers)))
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
                    owner.Figures.Value.Choose(static figure => figure.Hosted).Strict(), owner.Looks.Value.Filter(static look => !look.Effects.IsEmpty).Strict(), handlers.Draws)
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
        bool states = !next.Looks.IsEmpty || Lighting.IsSome || !ClippingPlanes.IsEmpty || DepthRange.IsSome;
        ViewConduit plain = this with { Lighting = None, ClippingPlanes = [], DepthRange = None };
        Seq<Guid> views = next.Views.Map(static held => toSeq(held.Keys)).IfNone([]).Strict();
        return (next.Views.IsSome && views.IsEmpty) || (!states && next.Lists.IsEmpty) ? IO.pure(Seq<rhino_handle>())
            : Native.Available ? ((states ? Seq(Attached(default, next.Looks, views)) : []) + next.Lists.Map(list => plain.Attached(list, [], views))).MapM(static host => host)
            : IO.fail<Seq<rhino_handle>>(Native.Unavailable);
    }

    private unsafe IO<rhino_handle> Attached(rhino_handle list, Seq<ObjectLook> looks, Seq<Guid> views)
        => Native.Acquire(views, (session, attached) => {
            using SimpleArrayGeometryPointer? lights = Lighting.Map(static held => new SimpleArrayGeometryPointer(held.Lights)).ValueUnsafe();
            rhino_status status = ObjectLook.Rows(looks, rows => {
                fixed (Guid* viewports = views.AsSpan())
                fixed (Plane* cuts = ClippingPlanes.AsSpan())
                fixed (Interval* depth = DepthRange.ToSeq().AsSpan())
                fixed (rhino_view_side* side = Side.Map(static held => held.Line.Value.Beside(held.Opposite)).ToSeq().AsSpan())
                fixed (rhino_object_look* entries = rows) {
                    rhino_host host = new() {
                        kind = rhino_host_kind.conduit,
                        data = new() {
                            conduit = new() {
                                viewports = viewports,
                                viewport_count = (nuint)views.Count,
                                looks = entries,
                                look_count = (nuint)rows.Length,
                                clipping = cuts,
                                clipping_count = (nuint)ClippingPlanes.Count,
                                depth = depth,
                                side = side,
                                lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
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
                    return HostNative.rhino_host_add(session, list, &host, attached);
                }
            });
            GC.KeepAlive(this);
            return status;
        });
}
