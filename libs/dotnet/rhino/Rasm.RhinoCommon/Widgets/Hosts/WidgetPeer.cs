using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal abstract unsafe class WidgetPeer : IDisposable {
    internal abstract IO<rhino_status> On(rhino_display_event raised);
    internal abstract rhino_status Adopted(uint hovered);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rhino_status Raised(void* context, rhino_display_event* raised) => Native.Dispatch<WidgetPeer>(context,
        peer => raised->kind is rhino_display_event_kind.adopted ? peer.Adopted(raised->held) : Session.Run(peer.On(*raised)));

    public abstract void Dispose();

    protected static bool Declined(Error error) => error.Only(RhinoReason.Declined);
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class WidgetPeer<TState>(
    WidgetSource<TState>.State source,
    RhinoDoc document,
    IO<(Widget Widget, WidgetState<TState> State)> defined,
    Atom<Seq<CameraPicture>> pictures,
    Atom<HashMap<CameraPicture.FrameKey, bool>> readiness,
    IO<Unit> retire,
    Func<IO<Unit>, IO<Unit>> serialize,
    EnvIO scope) : WidgetPeer where TState : notnull {

    // --- [STATE]

    private sealed record Definition(DisplayList List, Widget Authored, Seq<CameraPicture> Pictures, HashSet<DisplayImage> Images, bool Keyframed) {
        internal HashMap<Key, Point3d> Targets { get; } = List.Targets;

        internal bool Repeats(Definition held)
            => Keyframed == held.Keyframed && List.Values.Span.SequenceEqual(held.List.Values.Span) && Placed(held.Pictures, Pictures);
    }

    private readonly Atom<Option<Definition>> _shown = Atom(Option<Definition>.None);
    private readonly Atom<Option<StyleEnvironment>> _environment = Atom(Option<StyleEnvironment>.None);
    private readonly Atom<rhino_handle> _handle = Atom(default(rhino_handle));
    private readonly Ref<Seq<(Key Key, IO<Unit> Cancel)>> _pressed = Ref(Seq<(Key Key, IO<Unit> Cancel)>());
    private readonly Ref<HashMap<DisplayImage, Owned<rhino_handle>>> _images = Ref(HashMap<DisplayImage, Owned<rhino_handle>>());
    private readonly Ref<Option<Owned<Seq<rhino_handle>>>> _attached = Ref(Option<Owned<Seq<rhino_handle>>>.None);
    private Definition? _pending;
    private DisplayList? _spare;
    private bool _defining;

    private IO<Definition> Current => IO.lift(() => _shown.Value.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))));

    private IO<DisplayList> Shown => Current.Map(static held => held.List);

    private static bool Placed(Seq<CameraPicture> exposed, Seq<CameraPicture> fresh)
        => exposed.Count == fresh.Count && exposed.Zip(fresh).ForAll(static pair => pair.First.SamePlacement(pair.Second));

    internal ShownWidget Widget
        => new(Native.Call<BoundingBox>(typeof(TState), (session, bounds) => HostNative.rhino_display_list_bounds_read(session, _handle.Value, bounds)), WidgetNeeds.None) {
            Handle = _handle.Value,
            IsAdopting = () => Volatile.Read(ref _pending) is not null,
            Targets = Current.Map(static held => held.Targets),
            Defined = Current.Map(static held => held.Authored),
            Pressed = (doc, _, _) => Native.Call<Unit>(typeof(TState), (session, _) => HostNative.rhino_display_list_drag(session, _handle.Value, doc.RuntimeSerialNumber))
                | @catch(Declined, static _ => unitIO),
        };

    // --- [LIFECYCLE]

    internal IO<ShownWidget> Added
        => from first in Lowering
           from registered in Listed(first.List,
               Native.Register(typeof(TState), this, (session, context, list) =>
                   first.List.Add(session, new rhino_display_callbacks { @on = &Raised, released = &Native.Released, context = context }, list)))
           from held in _handle.SwapIO(_ => registered)
           from installed in IO.lift(() => Publish(first))
           select Widget;

    internal IO<Unit> Refreshed
        => serialize((from fresh in Lowering
                      from prior in Current
                      from defined in Listed(fresh.List, Native.Call<Unit>(typeof(TState), (session, _) => Define(session, fresh, prior)))
                      from retired in retire
                      select unit).Ensuring(RetiredImages).OnMainThread);

    internal IO<Unit> Closed => Canceled.Map(unit).OnMainThread;

    private rhino_status Define(rhino_session* session, Definition fresh, Definition shown) {
        Definition? pending = Volatile.Read(ref _pending);
        Definition held = pending ?? shown;
        return (fresh.List.Shaped(held.List), pending) switch {
            (true, null) when fresh.Repeats(shown) => Publish(fresh),
            (true, { } waiting) when fresh.Repeats(waiting) => ignore(Interlocked.Exchange(ref _pending, fresh)).Return(Recycled(waiting.List)).Return(rhino_status.done),
            (true, null) => Revalued(session, fresh, shown),
            (true, not null) or (false, _) => Defined(session, fresh, held.List),
        };
    }

    private rhino_status Revalued(rhino_session* session, Definition fresh, Definition shown) {
        rhino_status valued = fresh.List.Revalue(session, _handle.Value, shown.List, !fresh.Keyframed);
        return valued is rhino_status.done ? Publish(fresh) : valued;
    }

    private rhino_status Defined(rhino_session* session, Definition fresh, DisplayList prior) {
        Definition? replaced = Interlocked.Exchange(ref _pending, fresh);
        _defining = true;
        Fin<rhino_status> status = Try.lift(() => fresh.List.Define(session, _handle.Value, prior)).Run();
        _defining = false;
        Unit settled = status.Exists(static held => held is rhino_status.done)
            ? Optional(replaced).Map(static held => held.List).Map(Recycled).IfNone(unit)
            : ignore(Interlocked.CompareExchange(ref _pending, replaced, fresh));
        return settled.Return(status.ThrowIfFail());
    }

    internal override rhino_status Adopted(uint hovered)
        => Optional(Interlocked.Exchange(ref _pending, value: null)).Map(adopted => {
            rhino_status published = Publish(adopted, source.Host is WidgetHost.Overlay ? None : Some(hovered));
            return (_defining ? unit : ignore(MainLoop.Post(IO.lift(() => _handle.Value.pool is not 0u
                ? ignore(Session.StartAsync(serialize(RetiredImages.OnMainThread), nameof(WidgetPeer))) : unit)).RunSafe())).Return(published);
        }).IfNone(rhino_status.done);

    private rhino_status Publish(Definition fresh, Option<uint> hovered = default) {
        Option<Definition> prior = _shown.Value;
        Seq<CameraPicture> exposed = pictures.Value;
        ignore(_shown.Swap(_ => Some(fresh)));
        ignore(when(!Placed(exposed, fresh.Pictures), pictures.SwapIO(_ => fresh.Pictures).Map(unit) >> MainLoop.Post(
            IO.lift(() => _handle.Value.pool is not 0u).Bind(active => when(active, Commits.Drawn(document,
                (exposed + fresh.Pictures).Exists(static picture => picture.Projection is PictureProjection.Standing or PictureProjection.Worn)
                    ? new Redraw.AllViews(Deferred: true)
                    : new Redraw.Overlays(), unitIO)).As()))).As().RunSafe());
        ignore(hovered.Map(fresh.List.Hovered).Map(Pointed));
        return prior.Map(static held => held.List).Map(Recycled).IfNone(unit).Return(rhino_status.done);
    }

    private Unit Recycled(DisplayList spent) => ignore(Interlocked.CompareExchange(ref _spare, spent.Cleared(), comparand: null));

    private Unit Pointed(Option<Key> key)
        => key == source.ObservedHover.Value ? unit : ignore(source.ObservedHover.Swap(_ => key));

    private static IO<T> Listed<T>(DisplayList list, IO<T> sent)
        => sent.Catch(error =>
            from refused in Native.Call<rhino_refused_row>(typeof(TState), list.Refused)
            from named in IO.lift(refused.status.ToFin($"{typeof(TState).Name} {list.Named(refused)}", unit))
            from failed in IO.fail<T>(error)
            select failed).As();

    public override void Dispose() => ignore((Interlocked.Exchange(ref _pending, value: null), _shown.Swap(static _ => None), Interlocked.Exchange(ref _spare, value: null),
        _environment.Swap(static _ => None), _handle.Swap(static _ => default), pictures.Swap(static _ => [])));

    // --- [LOWERING]

    private IO<Definition> Lowering
        => from held in defined
           from presence in source.Presence
           from environment in StyleEnvironment.Of(held.State.Theme, _environment.Value)
           from kept in _environment.SwapIO(_ => Some(environment))
           from available in readiness.ValueIO
           let adopted = held.Widget.Pictures.Map(picture => picture.Adopted(available)).Strict()
           let shown = held.Widget with { Parts = held.Widget.Parts.Bind(part => CameraPicture.WithPlaceholders(part, available)).Strict() }
           from widget in Paintings.Mounted(shown, held.State.Theme, source.Session.Value)
           from shadows in StyleEnvironment.Rasters(widget.Styles(presence.StyleSheet), environment)
           let images = toHashSet(widget.Parts.Bind(static part => part.Primitives)
               .Choose(static primitive => primitive switch {
                   Primitive.Image { Of: var raster } => Some(raster),
                   Primitive.Inset.Pixels { Picture: var raster } => Some<DisplayImage>(raster),
                   Primitive.Inset.Model { Annotations: var annotations } => annotations.Map<DisplayImage>(static raster => raster),
                   CameraPicture or Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Samples or Primitive.Ruler or Primitive.Shape
                       or Primitive.Label or Primitive.Field or Primitive.Burst or Primitive.Inset.Texture or Primitive.Painting or Primitive.Object or Primitive.Grip => None,
               })
               + shadows.Map(static shadow => shadow.Image))
           from handles in toSeq(images).Traverse(image => _images.Value.Find(image)
                   .Match(Some: static owned => IO.pure(owned.Value), None: () => Scopes.Replace(_images, image, image.Added).Scoped(Some(scope)))
                   .Map(handle => (Image: image, Handle: handle)))
               .As()
           let lookup = toHashMap(handles.Map(static row => (row.Image, row.Handle)))
           let renewed = environment.Renewed(toHashMap(shadows.Map(shadow => (shadow.Key, lookup.Find(shadow.Image).IfNone(default(rhino_handle))))))
           from list in IO.lift(() => Interlocked.Exchange(ref _spare, value: null) ?? new DisplayList())
           from lowered in IO.lift(list.Lowered(widget, presence, source.Host, Stated(held.State), renewed, document, source.Controls.Value,
               image => lookup.Find(image).IfNone(default(rhino_handle))))
           select new Definition(list, held.Widget, adopted, images, held.State.Transitions.Keyframed);

    private IO<Unit> RetiredImages
        => from live in IO.lift(() => _shown.Value.Map(static held => held.Images).IfNone(HashSet<DisplayImage>()))
           let pending = _pending?.Images ?? HashSet<DisplayImage>()
           from retired in toSeq(_images.Value.Keys).Filter(image => !live.Contains(image) && !pending.Contains(image))
               .Traverse(image => Scopes.Clear(_images, image)).As()
           select unit;

    private rhino_presence_flags Stated(WidgetState<TState> state)
        => (source.Follows || state.Observed ? rhino_presence_flags.follows : rhino_presence_flags.none)
            | (state.Transitions.Keyframed ? rhino_presence_flags.keyframed : rhino_presence_flags.none)
            | rhino_presence_flags.observe;

    // --- [HOSTS]

    internal IO<Unit> Attached
        => source.Host is WidgetHost.Drawn
            ? unitIO
            : Scopes.Replace(_attached, Ports.Bind(ports => ports.Traverse(port =>
                Native.Acquire(source.Host, (session, attached) => Hosted(session, port, attached))).As())).Scoped(Some(scope)).Map(static _ => unit);

    private IO<Seq<Guid>> Ports
        => source.Host switch {
            WidgetHost.Overlay overlay when overlay.View is not ViewScope.Every || overlay.Viewports.IsSome => Viewed(overlay, static (_, viewport) => viewport.Id),
            WidgetHost.Overlay or WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips or WidgetHost.Drawn => IO.pure(Seq(Guid.Empty)),
        };

    private IO<Seq<T>> Viewed<T>(WidgetHost.Overlay overlay, Func<RhinoView, RhinoViewport, T> read) where T : notnull
        => overlay.View switch {
            ViewScope.One { Target: var target } => Viewports.With(document, target, held => IO.pure(
                Conversions.Present(overlay.Viewports.ForAll(shows => shows(held.View)), read(held.View, held.Viewport)).ToSeq())),
            ViewScope.Active => IO.lift(() => Optional(document.Views.ActiveView).Filter(view => overlay.Viewports.ForAll(shows => shows(view)))
                .Map(view => read(view, view.ActiveViewport)).ToSeq()),
            ViewScope.Every => IO.lift(() => toSeq(document.Views.GetViewList(ViewTypeFilter.All))
                .Filter(view => overlay.Viewports.ForAll(shows => shows(view))).Map(view => read(view, view.ActiveViewport)).Strict()),
        };

    private rhino_status Hosted(rhino_session* session, Guid viewport, rhino_handle* attached)
        => Native.Archived(source.Host is WidgetHost.DocumentObject placing ? placing.Attributes : None, archived => {
            Seq<Guid> associated = source.Host is WidgetHost.DocumentObject { Associated: var held } ? held : [];
            fixed (Guid* pinned = associated.AsSpan()) {
                rhino_host host = source.Host switch {
                    WidgetHost.Overlay overlay => new() {
                        kind = rhino_host_kind.overlay,
                        data = new() {
                            overlay = new() {
                                viewport = viewport,
                                owner = overlay.Owner.IfNone(Guid.Empty),
                                document = overlay.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                            },
                        },
                    },
                    WidgetHost.DocumentObject placed => new() {
                        kind = rhino_host_kind.widget,
                        data = new() {
                            widget = new() {
                                associated = pinned,
                                associated_count = (nuint)associated.Count,
                                attributes = archived,
                                document = placed.Document.RuntimeSerialNumber,
                                follows = placed.MovesWithAssociated,
                            },
                        },
                    },
                    WidgetHost.Unselectable phantom => new() { kind = rhino_host_kind.phantom, data = new() { phantom = phantom.Document.RuntimeSerialNumber } },
                    WidgetHost.Grips grips => new() {
                        kind = rhino_host_kind.grips,
                        data = new() { grips = new() { document = grips.Document.RuntimeSerialNumber, id = grips.Object } },
                    },
                    WidgetHost.Drawn => default,
                };
                rhino_status status = HostNative.rhino_host_add(session, _handle.Value, &host, attached);
                GC.KeepAlive(source);
                return status;
            }
        }).IfFail(rhino_status.invalid);

    internal IO<Unit> Watched
        => source.Host switch {
            WidgetHost.DocumentObject => Opened.Within(_ => Detached, Delivery.Started),
            WidgetHost.Unselectable => (Opened + DocumentEvents.UnitsChanged.In(document).Signal()).Within(_ => Detached, Delivery.Started),
            WidgetHost.Overlay { View: ViewScope.Active or ViewScope.One { Target: ViewportTarget.Active } } =>
                (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler)
                        .Documented(static args => Conversions.Serial(args.View.Document)).In(document).Signal()
                    + Viewports.DetailChanged.In(document).Signal()).PerTurn().Within(_ => Attached, Delivery.Started),
            WidgetHost.Overlay { Viewports.IsSome: true } =>
                (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
                .Documented(static args => Conversions.Serial(args.View.Document)).In(document).PerTurn().Within(_ => Attached, Delivery.Started),
            WidgetHost.Overlay or WidgetHost.Grips or WidgetHost.Drawn => unitIO,
        };

    internal IO<Unit> Themed => RhinoTheme.Changed.Within(_ => _environment.SwapIO(static _ => None).Map(static _ => unit));

    private HostEvent<Unit> Opened => DocumentEvents.Opened.In(document).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private IO<Unit> Detached => Refreshed >> Attached;

    // --- [EVENTS]

    private IO<Unit> Ran(DisplayList shown, StateEdit edit, rhino_display_event raised) {
        Point3d point = raised.point;
        IO<Unit> Drop(Guid id)
            => use(() => new ObjRef(document, id, raised.component)).Bind(first =>
                (from onto in shown.Receivers(edit)
                 from view in Optional(document.Views.ActiveView)
                 let at = view.ActiveViewport.WorldToClient(point)
                 where at.IsValid
                 select Picks.Within(view.ActiveViewport,
                     new PickRequest(new PickRegion.At(new System.Drawing.Point(
                         (int)double.Round(at.X, MidpointRounding.ToEven), (int)double.Round(at.Y, MidpointRounding.ToEven)))) {
                         SubObjectSelectionEnabled = true,
                     }, context => Offered(first, onto, context))).IfNone(() => edit.Ran([first], point))).Bracket();

        IO<Unit> Offered(ObjRef first, ObjectType onto, Rhino.Input.Custom.PickContext context)
            => Scopes.Acquired(Calls.Many(() => document.Objects.PickObjects(context), minimum: 0)).Bind(hits =>
                edit.Ran(first.Cons(hits.Filter(hit => hit.Object() is { } target && (target.ObjectType & onto) is not ObjectType.None
                    && (hit.ObjectId != first.ObjectId || !hit.GeometryComponentIndex.Equals(first.GeometryComponentIndex)))), point));

        return Conversions.Present(raised.@object.id).Match(Some: Drop, None: () => edit.Ran([], point));
    }

    internal override IO<rhino_status> On(rhino_display_event raised)
        => IO.lift(Conversions.Known(raised.kind)).Bind(kind => kind switch {
            rhino_display_event_kind.adopted => IO.lift(() => Adopted(raised.held)),
            rhino_display_event_kind.scrub => Shown.Bind(shown => IO.lift(shown.Scrubbed(raised.held, raised.point, source.Theme.Value))).Map(value => {
                *raised.scrubbed = value;
                return rhino_status.done;
            }),
            rhino_display_event_kind.hovered => Shown.Map(shown => Pointed(shown.Hovered(raised.held)).Return(rhino_status.done)),
            rhino_display_event_kind.moved => Written(raised, EditPhase.Preview),
            rhino_display_event_kind.dropped => Written(raised, EditPhase.Commit).Bind(status => Replaced(raised.replacement).Map(_ => status)),
            rhino_display_event_kind.ran => from shown in Shown
                                            from edit in IO.lift(shown.Edit(raised.edit).ToFin(Fault.Of(RhinoReason.OutOfRange, raised.edit)))
                                            from ran in Ran(shown, edit, raised)
                                            select rhino_status.done,
            rhino_display_event_kind.canceled => Canceled,
            rhino_display_event_kind.transforming => source.Responses.Transforming.Traverse(send => send(raised.xform)).As().Map(static _ => rhino_status.done),
            rhino_display_event_kind.transformed => source.Responses.Transformed.Match(
                Some: transform => source.Source.Write(new Commit<TState>("Transform", state => transform(state, raised.xform))).Map(static _ => rhino_status.done),
                None: static () => IO.pure(rhino_status.done)),
            rhino_display_event_kind.grips_deleted => source.Responses.GripsDeleted.Match(
                Some: remove => source.Source.Write(new Commit<TState>("Delete grips",
                        par(flip(remove), toSeq(new ReadOnlySpan<uint>(raised.parts, checked((int)raised.part_count)).ToArray()))))
                    .Bind(_ => Replaced(raised.replacement))
                    .Map(static _ => rhino_status.done),
                None: static () => IO.pure(rhino_status.declined)),
            rhino_display_event_kind.removed => source.Responses.Removed.Traverse(send => send(raised.@object.id)).As()
                .Ensuring(MainLoop.Post(IO.lift(scope.Dispose)))
                .Map(static _ => rhino_status.done),
            rhino_display_event_kind.detached => source.Responses.Detached.Traverse(send => send(raised.@object.id)).As()
                .Bind(_ => MainLoop.Post(IO.lift(() => ignore(Session.StartAsync(Detached, nameof(Detached))))))
                .Map(static _ => rhino_status.done),
        });

    private IO<rhino_status> Written(rhino_display_event raised, EditPhase phase)
        => from shown in Shown
           from valid in IO.lift(Fault.Unless(raised.value_count == raised.part_count, RhinoReason.Mismatched, raised.value_count))
           let values = new ReadOnlySpan<double>(raised.values, checked((int)raised.value_count)).ToArray()
           let columns = new ReadOnlySpan<uint>(raised.parts, checked((int)raised.part_count)).ToArray()
           let pressed = toHashMap(_pressed.Value)
           let changed = shown.Bounds.Filter(row => pressed.ContainsKey(row.Bound.Key)
                   || (System.Array.BinarySearch(columns, row.First) switch {
                       >= 0 => true,
                       var before => ~before < columns.Length && columns[~before] - row.First < row.Codec.Count,
                   })).Choose(Option<(Bound Bound, BoundComponents Codec, double[] Next)> (row) => {
                       double[] next = [.. System.Linq.Enumerable.Range((int)row.First, row.Codec.Count)
                   .Select(index => System.Array.BinarySearch(columns, (uint)index) is >= 0 and var at ? values[at] : shown.Values.Span[index])];
                       return Conversions.Present(pressed.ContainsKey(row.Bound.Key) || !next.AsSpan().SequenceEqual(shown.Values.Span.Slice((int)row.First, row.Codec.Count)),
                           (Bound: row.Bound, Codec: row.Codec, Next: next));
                   })
           from writes in changed.MapM(row => IO.lift(() => from write in row.Codec.Written(row.Bound, row.Next, phase)
                                                            from cancel in row.Codec.Written(row.Bound, row.Next, EditPhase.Cancel)
                                                            select (Key: row.Bound.Key, Write: write, Cancel: cancel)))
           from kept in when(phase == EditPhase.Preview, _pressed.Exchange(_ => writes.Map(static row => (row.Key, row.Cancel))).Map(unit)).As()
           from written in source.Together(writes.Traverse(static row => row.Write).As().Map(static _ => unit))
           from released in when(phase == EditPhase.Commit, _pressed.Exchange(static _ => []).Map(unit)).As()
           select rhino_status.done;

    private IO<rhino_status> Canceled
        => from pressed in _pressed.Exchange(static _ => [])
           from written in when(!pressed.IsEmpty, source.Together(pressed.Traverse(static row => row.Cancel).As().Map(static _ => unit))).As()
           select rhino_status.done;

    // --- [SHELLS]

    private IO<Unit> Replaced(void** replacement)
        => (replacement is null ? None : source.Responses.Replaced).Traverse(construct =>
            (from states in source.Source.Read
             from state in IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))
             from made in Scopes.Acquired(construct(state, Fidelity.Final), static held => IO.lift(() => ObjectTracking.Released(held)).OnMainThread)
             from moved in IO.lift(() => ObjectTracking.Transferred(document.Objects, made, replacement)).OnMainThread
             select moved).Bracket()).As().Map(static _ => unit);
}
