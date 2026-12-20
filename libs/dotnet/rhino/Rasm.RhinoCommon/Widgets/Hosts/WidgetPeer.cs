using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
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
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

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

    protected static Fin<Unit> Transfer(ObjectTable objects, RhinoObject made, void** replacement)
        => OwnedPointer(made) is not 0 and var native && *replacement is null && made.Document is null
            ? Conversions.Present(made.RuntimeSerialNumber).ToFin(Fault.Of(RhinoReason.Invalid, made.GetType()))
                .Bind(serial => Try.lift(() => Track(objects, serial, made, native)).Run()
                    .Bind(_ => Fault.Unless(Tracked(objects)?.TryGetValue(serial, out RhinoObject? accepted) is true && ReferenceEquals(accepted, made), RhinoReason.Taken, serial))
                    .BiMap(
                        Succ: _ => {
                            ObjectSerial(made) = serial;
                            OwnedPointer(made) = 0;
                            GC.SuppressFinalize(made);
                            *replacement = (void*)native;
                            return unit;
                        },
                        Fail: error => {
                            Optional(Tracked(objects)).Filter(tracked => tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                                .Iter(tracked => tracked.Remove(serial));
                            return error;
                        }))
            : Fault.Of(RhinoReason.Invalid, made.GetType());

    protected static Unit Release(RhinoObject made) => OwnedPointer(made) is not 0 && made.Document is null ? fun(made.Dispose)() : unit;

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref System.Collections.Generic.SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);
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

    private readonly Atom<(Option<Definition> Shown, Option<Definition> Pending, rhino_handle Handle, bool Sending)> _mount = Atom(
        (Option<Definition>.None, Option<Definition>.None, default(rhino_handle), false));
    private readonly Atom<Option<StyleEnvironment>> _environment = Atom(Option<StyleEnvironment>.None);
    private readonly Ref<(HashSet<Key> Keys, Seq<IO<Unit>> Cancel)> _pressed = Ref((HashSet<Key>(), Seq<IO<Unit>>()));
    private readonly Ref<HashMap<DisplayImage, Owned<rhino_handle>>> _images = Ref(HashMap<DisplayImage, Owned<rhino_handle>>());
    private readonly Ref<HashMap<Guid, Owned<rhino_handle>>> _attached = Ref(HashMap<Guid, Owned<rhino_handle>>());
    private readonly DisplayIdentity _identity = new();
    private DisplayList? _spare;
    private EditSamples? _edits;

    private IO<Definition> Current => IO.lift(() => _mount.Value.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))));

    private IO<DisplayList> Shown => Current.Map(static held => held.List);

    private static bool Placed(Seq<CameraPicture> exposed, Seq<CameraPicture> fresh)
        => exposed.Count == fresh.Count && exposed.Zip(fresh).ForAll(static pair => pair.First.SamePlacement(pair.Second));

    internal ShownWidget Widget
        => new(Native.Call<BoundingBox>(typeof(TState), (session, bounds) => HostNative.rhino_display_list_bounds_read(session, _mount.Value.Handle, bounds)), WidgetNeeds.None) {
            Handle = _mount.Value.Handle,
            IsAdopting = () => _mount.Value is ( { IsSome: true } shown, var pending, _, _)
                && (pending.IsSome || shown.Exists(static held => held.Authored.AwaitingSamples)),
            Targets = Current.Map(static held => held.Targets),
            Defined = Current.Map(static held => held.Authored),
            Edits = Some(_edits ??= new EditSamples(Sampled)),
            Pressed = (doc, _, _) => Native.Call<Unit>(typeof(TState), (session, _) => HostNative.rhino_display_list_drag(session, _mount.Value.Handle, doc.RuntimeSerialNumber))
                | @catch(static error => error.Only(RhinoReason.Declined), static _ => unitIO),
        };

    private IO<Unit> Sampled(EditSamples.Stage stage, Seq<(Key Key, Seq<double> Values)> values)
        => Shown.Bind(list => Native.Call<Unit>(typeof(TState), (session, _) => list.Sampled(session, _mount.Value.Handle, stage, values))).OnMainThread;

    // --- [LIFECYCLE]

    internal static IO<WidgetPeer<TState>> Mount(WidgetSource<TState>.State source, RhinoDoc document, (Widget Widget, WidgetState<TState> State) first,
        IO<(Widget Widget, WidgetState<TState> State)> define, Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.FrameKey, bool>> readiness, IO<Unit> retire)
        => Scopes.Serialized<WidgetPeer<TState>>(serialize =>
            from scope in IO.env
            let peer = new WidgetPeer<TState>(source, document, define, pictures, readiness, retire, serialize, scope)
            from shown in peer.Add(first)
            from attached in peer.Attached
            from watched in peer.Watched
            from themed in RhinoTheme.Changed.Within(_ => peer._environment.SwapIO(static _ => None).Map(unit))
            select (peer, peer.Canceled.Map(unit).OnMainThread));

    private IO<Unit> Add((Widget Widget, WidgetState<TState> State) initial)
        => from first in Lower(initial)
           from registered in Native.Register(typeof(TState), this, (session, context, list) =>
               first.List.Add(session, new rhino_display_callbacks { @on = &Raised, released = &Native.Released, context = context }, list))
               .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Reclaim(first.List))).As())
           from held in _mount.SwapIO(current => (current.Shown, current.Pending, registered, current.Sending))
           from installed in IO.lift(() => Publish(first))
           select unit;

    internal IO<Unit> Refreshed
        => serialize((from fresh in defined.Bind(Lower)
                      from defined in Current.Bind(prior => Native.Call<Unit>(typeof(TState), (session, _) => Define(session, fresh, prior)))
                          .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Reclaim(fresh.List))).As())
                      from retired in RetiredShapes
                      select unit).Ensuring(RetiredImages).OnMainThread);

    private rhino_status Define(rhino_session* session, Definition fresh, Definition shown) {
        Option<Definition> pending = _mount.Value.Pending;
        Definition held = pending.IfNone(shown);
        return (fresh.List.Shaped(held.List), pending) switch {
            (true, { IsNone: true }) when fresh.Repeats(shown) => Publish(fresh),
            (true, { IsNone: true }) => fresh.List.Revalue(session, _mount.Value.Handle, shown.List, !fresh.Keyframed) switch {
                rhino_status.done => Publish(fresh),
                var status => status,
            },
            (true, _) when fresh.Repeats(held) => ignore(_mount.Swap(current => (current.Shown, Some(fresh), current.Handle, current.Sending)))
                .Return(Recycled(held.List)).Return(rhino_status.done),
            _ => Defined(session, fresh, held.List, pending),
        };
    }

    private rhino_status Defined(rhino_session* session, Definition fresh, DisplayList prior, Option<Definition> replaced) {
        rhino_handle handle = _mount.Swap(current => (current.Shown, Some(fresh), current.Handle, true)).Handle;
        Fin<rhino_status> sent = Try.lift(() => fresh.List.Define(session, handle, prior)).Run();
        bool accepted = sent.Exists(static status => status is rhino_status.done);
        _ = _mount.Swap(current => (current.Shown, accepted ? current.Pending : replaced, current.Handle, false));
        return (accepted ? replaced.Iter(held => Recycled(held.List)) : unit).Return(sent.ThrowIfFail());
    }

    internal override rhino_status Adopted(uint hovered)
        => _mount.Value.Pending.Map(adopted => {
            rhino_status published = Publish(adopted, source.Host is WidgetHost.Overlay ? None : Some(hovered));
            return (_mount.Value.Sending ? unit : ignore(MainLoop.Post(IO.lift(() => _mount.Value.Handle.pool is not 0u
                ? ignore(Session.StartAsync(serialize((RetiredImages >> RetiredShapes).OnMainThread),
                    nameof(WidgetPeer))) : unit)).RunSafe())).Return(published);
        }).IfNone(rhino_status.done);

    private rhino_status Publish(Definition fresh, Option<uint> hovered = default) {
        Option<Definition> prior = _mount.Value.Shown;
        Seq<CameraPicture> exposed = pictures.Value;
        ignore(_mount.Swap(current => (Some(fresh), None, current.Handle, current.Sending)));
        ignore(when(!Placed(exposed, fresh.Pictures), pictures.SwapIO(_ => fresh.Pictures).Map(unit) >> MainLoop.Post(
            IO.lift(() => _mount.Value.Handle.pool is not 0u).Bind(active => when(active, Commits.Drawn(document,
                (exposed + fresh.Pictures).Exists(static picture => picture.Projection is PictureProjection.Standing or PictureProjection.Worn)
                    ? new Redraw.AllViews(Deferred: true)
                    : new Redraw.Overlays(), unitIO)).As()))).As().RunSafe());
        ignore(hovered.Map(fresh.List.Hovered).Map(Pointed));
        return prior.Map(static held => held.List).Map(Recycled).IfNone(unit).Return(rhino_status.done);
    }

    private Unit Recycled(DisplayList spent) => ignore(Interlocked.CompareExchange(ref _spare, spent.Cleared(), comparand: null));

    private Unit Reclaim(DisplayList spent) {
        var (shown, pending, _, _) = _mount.Value;
        return shown.Exists(frame => ReferenceEquals(frame.List, spent)) || pending.Exists(frame => ReferenceEquals(frame.List, spent)) ? unit : Recycled(spent);
    }

    private Unit Pointed(Option<Key> key)
        => key == source.ObservedHover.Value ? unit : ignore(source.ObservedHover.Swap(_ => key));

    public override void Dispose() {
        var (shown, pending, _, _) = _mount.Value;
        _ = (_mount.Swap(static _ => default), Interlocked.Exchange(ref _spare, value: null), _environment.Swap(static _ => None), pictures.Swap(static _ => []));
        _ = shown.Iter(static frame => ignore(frame.List.Cleared())).Return(pending.Iter(static frame => ignore(frame.List.Cleared())));
    }

    // --- [LOWERING]

    private IO<Definition> Lower((Widget Widget, WidgetState<TState> State) held)
        => from presence in source.Presence
           from environment in StyleEnvironment.Of(held.State.Theme, _environment.Value)
           from kept in _environment.SwapIO(_ => Some(environment))
           from available in readiness.ValueIO
           let adopted = held.Widget.Pictures.Map(picture => picture.Adopted(available)).Strict()
           let shown = held.Widget with { Parts = held.Widget.Parts.Bind(part => CameraPicture.WithPlaceholders(part, available)).Strict() }
           from widget in Paintings.Mounted(shown, held.State.Theme, source.Session.Value)
           from shadows in environment.Rasters(widget.Styles(presence.StyleSheet))
           let images = toHashSet(widget.Parts.Bind(static part => part.Primitives.Choose(static primitive => primitive switch {
               Primitive.Image { Of: var raster } => Some(raster),
               Primitive.Inset.Pixels { Picture: var raster } => Some<DisplayImage>(raster),
               Primitive.Inset.Model { Annotations: var annotations } => annotations.Map<DisplayImage>(static raster => raster),
               _ => None,
           })) + shadows.Map(static shadow => shadow.Image))
           from handles in toSeq(images).Traverse(image => _images.Value.Find(image)
                   .Match(Some: static owned => IO.pure(owned.Value), None: () => Scopes.Replace(_images, image, image.Added).Scoped(Some(scope)))
                   .Map(handle => (Image: image, Handle: handle)))
               .As()
           let lookup = toHashMap(handles.Map(static row => (row.Image, row.Handle)))
           from shaded in IO.lift(() => environment.Installed(toHashMap(shadows.Map(shadow => (shadow.Key, lookup.Find(shadow.Image).IfNone(default(rhino_handle)))))))
           from list in IO.lift(() => Interlocked.Exchange(ref _spare, value: null) ?? new DisplayList(_identity))
           from lowered in IO.lift(() => list.Lowered(widget, presence, source.Host, Stated(held.State), environment, document, source.Controls.Value,
               image => lookup.Find(image).IfNone(default(rhino_handle))))
               .Ensuring(outcome => when(outcome.IsFail, IO.lift(() => Recycled(list))).As())
           select new Definition(list, held.Widget, adopted, images, held.State.Transitions.Keyframed);

    private IO<Unit> RetiredImages
        => from current in _mount.ValueIO
           from retired in toSeq(_images.Value.Keys).Filter(image => !current.Shown.Exists(frame => frame.Images.Contains(image))
                    && !current.Pending.Exists(frame => frame.Images.Contains(image)))
               .Traverse(image => Scopes.Clear(_images, image)).As()
           select unit;

    private IO<Unit> RetiredShapes => unless(_mount.ValueIO.Map(static current => current.Pending.IsSome), retire).As();

    private rhino_presence_flags Stated(WidgetState<TState> state)
        => (source.Follows || state.Observed ? rhino_presence_flags.follows : rhino_presence_flags.none)
            | (state.Transitions.Keyframed ? rhino_presence_flags.keyframed : rhino_presence_flags.none)
            | rhino_presence_flags.observe;

    // --- [HOSTS]

    private IO<Unit> Attached
        => source.Host switch {
            WidgetHost.Overlay { Restricted: true } overlay => Reconcile(overlay).Scoped(Some(scope)),
            WidgetHost.Overlay or WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips => Attach(Guid.Empty).Scoped(Some(scope)),
            WidgetHost.Drawn => unitIO,
        };

    private IO<Unit> Reconcile(WidgetHost.Overlay overlay)
        => from wanted in overlay.Ports
           let current = toHashSet(_attached.Value.Keys)
           from added in toSeq(wanted - current).IterM(Attach)
           from removed in toSeq(current - wanted).IterM(id => Scopes.Clear(_attached, id))
           from repainted in when(wanted != current, overlay.Documents.Bind(documents => documents.IterM(doc => Commits.Drawn(doc, new Redraw.Overlays(), unitIO)))).As()
           select unit;

    private IO<Unit> Attach(Guid port)
        => Scopes.Replace(_attached, port, Native.Acquire(source.Host, (session, attached) => Hosted(session, port, attached))).Map(unit);

    private rhino_status Hosted(rhino_session* session, Guid viewport, rhino_handle* attached) {
        rhino_status AddHost(rhino_host host) => HostNative.rhino_host_add(session, _mount.Value.Handle, &host, attached);
        return source.Host switch {
            WidgetHost.Overlay overlay => AddHost(new() {
                kind = rhino_host_kind.overlay, data = new() {
                    overlay = new() {
                        viewport = viewport, owner = overlay.Owner.IfNone(Guid.Empty), document = overlay.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                    }
                }
            }),
            WidgetHost.DocumentObject placed => Native.Archived(placed.Attributes, archived => {
                fixed (Guid* pinned = placed.Associated.AsSpan())
                    return AddHost(new() {
                        kind = rhino_host_kind.widget,
                        data = new() {
                            widget = new() {
                                associated = pinned, associated_count = (nuint)placed.Associated.Count, attributes = archived,
                                document = placed.Document.RuntimeSerialNumber, follows = placed.MovesWithAssociated,
                            },
                        },
                    });
            }).IfFail(rhino_status.invalid),
            WidgetHost.Unselectable phantom => AddHost(new() { kind = rhino_host_kind.phantom, data = new() { phantom = phantom.Document.RuntimeSerialNumber } }),
            WidgetHost.Grips grips => AddHost(new() {
                kind = rhino_host_kind.grips,
                data = new() { grips = new() { document = grips.Document.RuntimeSerialNumber, id = grips.Object } }
            }),
            WidgetHost.Drawn => rhino_status.invalid,
        };
    }

    private IO<Unit> Watched
        => source.Host switch {
            WidgetHost.DocumentObject => Opened.Within(_ => Detached, Delivery.Started),
            WidgetHost.Unselectable => (Opened + DocumentEvents.UnitsChanged.In(document).Signal()).Within(_ => Detached, Delivery.Started),
            WidgetHost.Overlay { Restricted: true } overlay => overlay.Changed.Within(_ => serialize(Attached), Delivery.Started),
            WidgetHost.Overlay or WidgetHost.Grips or WidgetHost.Drawn => unitIO,
        };

    private HostEvent<Unit> Opened => DocumentEvents.Opened.In(document).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private IO<Unit> Detached => Refreshed >> Attached;

    // --- [EVENTS]

    private IO<Unit> Ran(DisplayList shown, StateEdit edit, rhino_display_event raised) {
        Point3d point = raised.point;
        RhinoDoc pickingDocument = Optional(RhinoDoc.FromRuntimeSerialNumber(raised.@object.document)).IfNone(document);
        IO<Unit> Drop(Guid id)
            => use(() => new ObjRef(pickingDocument, id, raised.component)).Bind(first =>
                (from onto in shown.Receivers(edit)
                 from view in Optional(pickingDocument.Views.ActiveView)
                 let at = view.ActiveViewport.WorldToClient(point)
                 where at.IsValid
                 select Picks.Within(view.ActiveViewport,
                     new PickRequest(new PickRegion.At(new System.Drawing.Point(
                         (int)double.Round(at.X, MidpointRounding.ToEven), (int)double.Round(at.Y, MidpointRounding.ToEven)))) {
                         SubObjectSelectionEnabled = true,
                     }, context => Offered(first, onto, context))).IfNone(() => edit.Ran([first], point))).Bracket();

        IO<Unit> Offered(ObjRef first, ObjectType onto, Rhino.Input.Custom.PickContext context)
            => Scopes.Acquired(Calls.Many(() => pickingDocument.Objects.PickObjects(context), minimum: 0)).Bind(hits =>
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
           let pressed = _pressed.Value
           from writes in IO.lift(shown.Bounds.Choose(row => Changed(row, shown.Values, raised, pressed.Keys.Contains(row.Codec.Bound.Key)))
               .Traverse(row => from write in row.Codec.Written(row.Next, phase)
                                from cancel in phase == EditPhase.Preview ? row.Codec.Written(row.Next, EditPhase.Cancel) : Fin.Succ(unitIO)
                                select (row.Codec.Bound.Key, Write: write, Cancel: cancel)).As())
           from captured in when(phase == EditPhase.Preview && pressed.Keys.IsEmpty, source.Captured.SwapIO(_ =>
               source.ObservedHover.Value.Filter(key => writes.Exists(row => key.Within(row.Key)))).Map(unit)).As()
           from kept in when(phase == EditPhase.Preview, _pressed.Exchange(_ => (toHashSet(writes.Map(static row => row.Key)), writes.Map(static row => row.Cancel))).Map(unit)).As()
           from written in source.Together(writes.IterM(static row => row.Write))
           from released in when(phase == EditPhase.Commit, _pressed.Exchange(static _ => default).Map(unit) >> source.Captured.SwapIO(static _ => None).Map(unit)).As()
           select rhino_status.done;

    private static Option<(BoundComponents Codec, double[] Next)> Changed(
        (uint First, BoundComponents Codec) row, ReadOnlyMemory<double> current, rhino_display_event raised, bool pressed) {
        ReadOnlySpan<uint> columns = new(raised.parts, checked((int)raised.part_count));
        ReadOnlySpan<double> values = new(raised.values, columns.Length);
        int found = columns.BinarySearch(row.First);
        int start = found >= 0 ? found : ~found;
        uint end = row.First + (uint)row.Codec.Count;
        if (!pressed && (start == columns.Length || columns[start] >= end)) return None;
        ReadOnlySpan<double> before = current.Span.Slice((int)row.First, row.Codec.Count);
        double[] next = before.ToArray();
        for (int at = start; at < columns.Length && columns[at] < end; at++) next[columns[at] - row.First] = values[at];
        return Conversions.Present(pressed || !before.SequenceEqual(next), (row.Codec, next));
    }

    private IO<rhino_status> Canceled
        => from pressed in _pressed.Exchange(static _ => default)
           from released in source.Captured.SwapIO(static _ => None)
           from written in when(!pressed.Cancel.IsEmpty, source.Together(pressed.Cancel.IterM(static cancel => cancel))).As()
           select rhino_status.done;

    // --- [SHELLS]

    private IO<Unit> Replaced(void** replacement)
        => (replacement is null ? None : source.Responses.Replaced).Traverse(construct =>
            (from states in source.Source.Read
             from state in IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))
             from made in Scopes.Acquired(construct(state, Fidelity.Final), static held => IO.lift(() => Release(held)).OnMainThread)
             from moved in IO.lift(() => Transfer(document.Objects, made, replacement)).OnMainThread
             select moved).Bracket()).As().Map(static _ => unit);
}
