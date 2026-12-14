using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal abstract unsafe class WidgetPeer : IDisposable {

    // --- [EVENTS]

    internal abstract IO<rasm_rhino_status> On(rasm_rhino_display_event raised);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rasm_rhino_status Raised(void* context, rasm_rhino_display_event* raised)
        => Native.Dispatch<WidgetPeer>(context, peer => Session.RunSafe(peer.On(*raised), CancellationToken.None));

    protected static double[] ValuesOf(rasm_rhino_display_event raised) => new ReadOnlySpan<double>(raised.values, (int)raised.value_count).ToArray();

    protected static string TextOf(rasm_rhino_display_event raised) => new ReadOnlySpan<char>(raised.text, (int)raised.text_count).ToString();

    // --- [HOSTS]

    internal static IO<UnitsAndTolerances> Tolerances(WidgetHost host)
        => IO.lift(() => host.Switch(
                overlay: static held => held.Document.Match(Some: static doc => doc, None: static () => Conversions.Required(RhinoDoc.ActiveDoc)),
                objectHost: static held => held.Document,
                phantom: static held => held.Document,
                grips: static held => held.Document)
            .Map(Space.Model.Read)).OnUiThread();

    // --- [LIFECYCLE]

    public abstract void Dispose();
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class WidgetPeer<T>(
    WidgetBinding<T> binding,
    Func<Declarations<T>, Widget> declare,
    WidgetHost host,
    bool nativeHost,
    Option<Func<T, IO<RhinoObject>>> shell,
    EnvIO scope,
    WidgetResources resources) : WidgetPeer where T : notnull {

    // --- [STATE]

    private readonly Ref<Option<Owned<rasm_rhino_handle>>> _attached = Ref(Option<Owned<rasm_rhino_handle>>.None);
    private readonly Ref<Peer> _peer = Ref(new Peer(None, None, None, Closed: false));
    private rasm_rhino_handle _handle;

    private sealed record Peer(Option<Accepted> Shown, Option<T> Pressed, Option<DisplayList> Spare, bool Closed) {
        public bool Shows(Accepted at) => Shown.Exists(shown => ReferenceEquals(shown, at));
    }

    private sealed record Accepted(T State, Declarations<T> Declared, Option<Error> Refused, DisplayList List, ReadOnlyMemory<double> Values);

    internal ShownWidget Widget => new(Native.Call<BoundingBox>(typeof(T), (session, bounds) => NativeMethods.rasm_rhino_display_list_bounds_read(session, _handle, bounds))) { Handle = _handle };

    private IO<Accepted> Current => IO.lift(() => _peer.Value.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))));

    private Peer Exchanged(Func<Peer, Peer> next)
        => atomic(() => {
            Peer prior = _peer.Value;
            _peer.Value = next(prior);
            return prior;
        });

    // --- [LIFECYCLE]

    internal IO<ShownWidget> Added(T initial)
        => Lowering(initial, held: false, refusal: None, (pending, fresh) =>
            Native.Register(typeof(T), this, (session, context, list) => Registered(session, context, list, pending, fresh)).Map(_ => Widget))
            .Catch(error => IO.lift(Dispose) >> IO.fail<ShownWidget>(error)).As();

    internal IO<Unit> Attached => nativeHost
        ? Products.Replace(_attached, Hosts.Attach(Widget, host)).Scoped(scope).Map(unit)
        : IO.pure(unit);

    public override void Dispose() {
        Peer closed = Exchanged(static _ => new Peer(None, None, None, Closed: true));
        closed.Spare.Iter(static spare => spare.Dispose());
        closed.Shown.Iter(static shown => shown.List.Dispose());
    }

    private rasm_rhino_status Registered(rasm_rhino_session* session, void* context, rasm_rhino_handle* list, Atom<Option<DisplayList>> pending, Accepted fresh) {
        rasm_rhino_status status = fresh.List.Add(session, new rasm_rhino_display_callbacks { on = &Raised, released = &Native.Released, context = context }, list);
        _handle = status is rasm_rhino_status.done ? *list : default;
        return status is rasm_rhino_status.done && !Installed(static peer => peer.Shown.IsNone, pending, fresh) ? rasm_rhino_status.declined : status;
    }

    // --- [EVENTS]

    internal override IO<rasm_rhino_status> On(rasm_rhino_display_event raised)
        => raised.kind switch {
            rasm_rhino_display_event_kind.moved => Moved(ValuesOf(raised)),
            rasm_rhino_display_event_kind.dropped => Dropped(ValuesOf(raised), raised.replacement),
            rasm_rhino_display_event_kind.ran => IO.pure(new EditArgument(TextOf(raised), Conversions.Present(raised.@object.id), raised.point))
                .Bind(argument => Committed(at => at.Declared.Ran(at.State, raised.edit, argument), Applied)),
            rasm_rhino_display_event_kind.canceled => Canceled,
            rasm_rhino_display_event_kind.transforming => binding.Transforming.Traverse(send => send(raised.xform)).As().Map(static _ => rasm_rhino_status.done),
            rasm_rhino_display_event_kind.transformed => binding.Transformed.Match(
                Some: transform => Committed(_ => IO.pure<Func<T, Fin<T>>>(state => transform(state, raised.xform)), Applied),
                None: static () => IO.pure(rasm_rhino_status.done)),
            rasm_rhino_display_event_kind.grips_deleted => Deleted(toSeq(new ReadOnlySpan<uint>(raised.parts, checked((int)raised.part_count)).ToArray()), raised.replacement),
            rasm_rhino_display_event_kind.removed => Residence(new WidgetResidence.Removed(raised.@object.id)),
            rasm_rhino_display_event_kind.detached => Residence(new WidgetResidence.Detached(raised.@object.id)),
        };

    private IO<rasm_rhino_status> Residence(WidgetResidence raised)
        => IO.pure(raised).Bind(eventArgs => binding.ResidenceChanged.Traverse(send => send(eventArgs)).As())
            .Finally(when(raised is WidgetResidence.Removed, IO.lift(scope.Dispose)).As())
            .Map(static _ => rasm_rhino_status.done);

    private IO<rasm_rhino_status> Moved(double[] values)
        => from marked in _peer.Exchange(static peer => peer with { Pressed = peer.Pressed | peer.Shown.Map(static shown => shown.State) })
           from at in IO.lift(marked.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
           from change in IO.lift(Stepped(at, values, at.Values))
           from answer in change(at.State).Match(
               Succ: next =>
                   from installed in at.Declared.Observed || at.Refused.IsSome ? Lowered(at, next, held: true) : Updated(at, next, values)
                   from written in installed.Traverse(_ => Edited(new Edit<Func<T, Fin<T>>>.Changed(Applies: false, change))).As()
                   select installed.IsSome ? rasm_rhino_status.done : rasm_rhino_status.declined,
               Fail: error => Refusing(at, error, held: true))
           select answer;

    private IO<rasm_rhino_status> Dropped(double[] values, void** replacement)
        => from finished in _peer.Exchange(static peer => peer with { Pressed = None })
           from at in IO.lift(finished.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
           let original = finished.Pressed.IfNone(at.State)
           from outcome in OrRestored(at, original,
               (from change in IO.lift(Stepped(at, values, finished.Pressed.Map(state => at.Declared.Read(state, new double[at.Declared.Width])).Match(Some: static row => row, None: () => at.Values)))
                from next in IO.lift(change(original))
                select (Change: change, Next: next))
               .Bind(moved => Settled(at, original, moved.Next, Stored(moved.Change, moved.Next, replacement))))
           select outcome;

    private static Fin<Func<T, Fin<T>>> Stepped(Accepted at, double[] values, ReadOnlyMemory<double> original)
        => Fault.Unless(values.Length == at.Values.Length, RhinoReason.Mismatched, typeof(T)).Map(_ => at.Declared.Stepped(values, at.Values, original));

    private IO<rasm_rhino_status> Canceled
        => from finished in _peer.Exchange(static peer => peer with { Pressed = None })
           from restored in finished.Shown.Bind(shown => finished.Pressed.Map(state => Lowered(shown, state, held: false)))
               .Traverse(static restore => restore).As().Finally(Edited(new Edit<Func<T, Fin<T>>>.Cancel()))
           select rasm_rhino_status.done;

    private IO<rasm_rhino_status> Committed(Func<Accepted, IO<Func<T, Fin<T>>>> step, Func<Func<T, Fin<T>>, T, IO<Unit>> write)
        => from at in Current
           from stepped in step(at).Map(change => change(at.State).Map(next => (Change: change, Next: next)))
               | @catch(static error => error.IsExpected, static error => IO.pure(Fin.Fail<(Func<T, Fin<T>> Change, T Next)>(error)))
           from answer in stepped.Match(
               Succ: moved => Settled(at, at.State, moved.Next, write(moved.Change, moved.Next)),
               Fail: error => Refusing(at, error, held: false))
           select answer;

    private IO<rasm_rhino_status> Deleted(Seq<uint> parts, void** replacement)
        => binding.GripsDeleted.Match(
            Some: remove => Committed(_ => IO.pure<Func<T, Fin<T>>>(state => remove(state, parts)), (change, next) => Stored(change, next, replacement)),
            None: static () => IO.pure(rasm_rhino_status.declined));

    private IO<rasm_rhino_status> Settled(Accepted at, T original, T next, IO<Unit> write)
        => from installed in Lowered(at, next, held: false)
           from written in installed.Traverse(shown => OrRestored(shown, original, write)).As()
           select installed.IsSome ? rasm_rhino_status.done : rasm_rhino_status.declined;

    private IO<Unit> Stored(Func<T, Fin<T>> change, T next, void** replacement)
        => shell.Match(Some: construct => Replaced(construct, next, replacement), None: () => Applied(change, next));

    private IO<Unit> Applied(Func<T, Fin<T>> change, T _) => Edited(new Edit<Func<T, Fin<T>>>.Changed(Applies: true, change));

    private IO<Unit> Edited(Edit<Func<T, Fin<T>>> edit) => IO.pure(edit).Bind(binding.Edited);

    private IO<TResult> OrRestored<TResult>(Accepted shown, T state, IO<TResult> written)
        => written.Catch(error => Lowered(shown, state, held: false) >> IO.fail<TResult>(error)).As();

    private IO<rasm_rhino_status> Refusing(Accepted at, Error error, bool held)
        => at.Refused == Some(error)
            ? IO.pure(rasm_rhino_status.declined)
            : Lowered(at, at.State, held, refusal: Some(error)).Map(static _ => rasm_rhino_status.declined);

    // --- [CHANGES]

    internal IO<Unit> Refreshed
        => (from next in binding.Read
            let peer = _peer.Value
            from at in IO.lift(peer.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
            let held = peer.Pressed.IsSome
            from installed in Lowered(at, next, held, held ? at.Refused : None, animate: !held)
            select unit).OnUiThread();

    internal IO<Unit> Detached => Refreshed >> Attached;

    internal IO<Unit> Themed => writeIO(resources.Environment, Option<StyleEnvironment>.None).Bind(_ => Refreshed).OnUiThread();

    // --- [LOWERING]

    private IO<Option<Accepted>> Lowered(Accepted at, T next, bool held, Option<Error> refusal = default, bool animate = false)
        => IO.lift(() => _peer.Value.Shows(at)).Bind(showing => showing
            ? from installed in Lowering(next, held, refusal, (pending, fresh) =>
                  Native.Find<Unit>(typeof(T), (session, _) => Defined(session, at, pending, fresh, animate))
                      .Map(defined => defined.Map(_ => fresh)))
              from trimmed in installed.Traverse(static shown => shown.List.Trimmed).As()
              select installed
            : IO.pure(Option<Accepted>.None));

    private IO<TResult> Lowering<TResult>(T next, bool held, Option<Error> refusal, Func<Atom<Option<DisplayList>>, Accepted, IO<TResult>> cross)
        => IO.lift(() => Rented().Map(static list => (List: list, Pending: Atom(Some(list))))).Bracket(
            Use: rented =>
                from tolerances in Tolerances(host)
                from presence in binding.Presence
                from locks in binding.Locks
                from fresh in IO.lift(() => new Declarations<T>(next, new StateReading(tolerances, held, refusal), locks, rented.List.Values, rented.List.Declared))
                from widget in IO.lift(() => declare(fresh))
                from lowered in rented.List.Lowered(widget, presence, host, Stated(fresh))
                from crossed in cross(rented.Pending, new Accepted(next, fresh, refusal, rented.List, rented.List.Values.Held))
                select crossed,
            Fin: rented => IO.lift(() => rented.Pending.Value.Iter(Returned))).Scoped(scope);

    private rasm_rhino_presence_flags Stated(Declarations<T> fresh) => binding.Follows || fresh.Observed ? rasm_rhino_presence_flags.follows : default;

    private Fin<DisplayList> Rented()
        => Exchanged(static peer => peer with { Spare = None }) is { Closed: false, Spare: var spare }
            ? spare.IfNone(() => new DisplayList(resources)).Cleared()
            : Errors.Closed;

    private void Returned(DisplayList list) {
        Peer prior = Exchanged(peer => peer.Closed ? peer : peer with { Spare = peer.Spare | Some(list) });
        Conversions.Present(prior.Closed || prior.Spare.IsSome, list).Iter(static surplus => surplus.Dispose());
    }

    private Option<Peer> Published(Func<Peer, bool> expected, Accepted next)
        => Some(Exchanged(peer => !peer.Closed && expected(peer) ? peer with { Shown = Some(next) } : peer)).Filter(prior => !prior.Closed && expected(prior));

    private bool Installed(Func<Peer, bool> expected, Atom<Option<DisplayList>> pending, Accepted fresh) {
        Option<Peer> replaced = Published(expected, fresh);
        pending.Swap(held => replaced.IsSome ? None : held);
        replaced.Bind(static prior => prior.Shown).Iter(shown => Returned(shown.List));
        return replaced.IsSome;
    }

    // --- [CROSSING]

    private rasm_rhino_status Defined(rasm_rhino_session* session, Accepted at, Atom<Option<DisplayList>> pending, Accepted fresh, bool animate)
        => !_peer.Value.Shows(at) ? rasm_rhino_status.declined
        : fresh.List.Define(session, _handle, at.List, at.Values.Span, fresh.Declared.Width, animate) switch {
            rasm_rhino_status.done when !Installed(peer => peer.Shows(at), pending, fresh) => rasm_rhino_status.declined,
            var status => status,
        };

    private IO<Option<Accepted>> Updated(Accepted at, T next, double[] values) {
        Accepted updated = at with { State = next, Values = at.Declared.Read(next, values) };
        return Native.Find<Unit>(typeof(T), (session, _) => _peer.Value.Shows(at)
            ? DisplayList.SetValues(session, _handle, updated.Values.Span[..at.Declared.Width], default) switch {
                rasm_rhino_status.done when Published(peer => peer.Shows(at), updated).IsNone => rasm_rhino_status.declined,
                var status => status,
            }
            : rasm_rhino_status.declined).Map(installed => installed.Map(_ => updated));
    }

    private IO<Unit> Replaced(Func<T, IO<RhinoObject>> construct, T state, void** replacement)
        => IO.lift(Fault.Unless(replacement is not null, RhinoReason.Invalid, host)).Bind(_ => construct(state).Bracket(
             Use: made => IO.lift(() => host is WidgetHost.Grips grips && OwnedPointer(made) is var native && native != 0 && made.RuntimeSerialNumber is > 0u and var serial
                 ? Transfer(grips.Document.Objects, made, serial, native, replacement)
                 : Fault.Of(RhinoReason.Invalid, made.GetType())).OnUiThread(),
             Fin: static made => IO.lift(() => OwnedPointer(made) is 0 ? unit : fun(made.Dispose)()).OnUiThread())).Uninterruptible();

    private static Fin<Unit> Transfer(ObjectTable objects, RhinoObject made, uint serial, nint native, void** replacement)
        => Try.lift(fun(() => Track(objects, serial, made, native))).Run().BiMap(
            Succ: _ => {
                ObjectSerial(made) = serial;
                OwnedPointer(made) = 0;
                *replacement = (void*)native;
                return unit;
            },
            Fail: error => {
                Optional(Tracked(objects))
                    .Filter(tracked => tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                    .Iter(tracked => tracked.Remove(serial));
                return error;
            });

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);
}
