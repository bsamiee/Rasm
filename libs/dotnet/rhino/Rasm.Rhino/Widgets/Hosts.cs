using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Objects;
using Rasm.Rhino.UI.Inputs;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetHost {
    public sealed record Overlay : WidgetHost {
        public Option<RhinoDoc> Document { get; init; }
        public Option<Guid> Viewport { get; init; }
        public Option<Guid> Owner { get; init; }
    }

    public sealed record ObjectHost(RhinoDoc Document, string Singular, string Plural) : WidgetHost {
        public Seq<Guid> Associated { get; init; }
        public bool Follows { get; init; }
        public Option<ObjectAttributes> Attributes { get; init; }
    }

    public sealed record Phantom(RhinoDoc Document, string Singular, string Plural) : WidgetHost;

    public sealed record Grips(RhinoDoc Document, Guid Object) : WidgetHost;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record WidgetEvent {
    public sealed record Motion(double[] Values) : WidgetEvent;
    public sealed record Drop(double[] Values, nint Replacement) : WidgetEvent;
    public sealed record Run(uint Edit, EditArgument Argument) : WidgetEvent;
    public sealed record Cancel : WidgetEvent;
    public sealed record Transforming(Transform Matrix) : WidgetEvent;
    public sealed record Transformed(Transform Matrix) : WidgetEvent;
    public sealed record DeleteGrips(Seq<uint> Parts, nint Replacement) : WidgetEvent;
    public sealed record Residence(WidgetResidence Event) : WidgetEvent;
}

public sealed record ShownWidget(IO<BoundingBox> Bounds) {
    internal rasm_rhino_handle Handle { get; init; }

    [SupportedOSPlatform("macos")]
    internal unsafe IO<Unit> Draw(DisplayPipeline pipeline) =>
        IO.lift(() => Native.Invoke<Unit>(pipeline.Viewport.Id, (session, _) => NativeMethods.rasm_rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline))));
}

public sealed record DeclaredProperty<T>(string Caption, Measure Measure, T State, Seq<double> Values, Action<T, Span<double>> Read, Func<T, ReadOnlySpan<double>, Fin<T>> Set) {
    public string Captioned(int component) =>
        Measure.Components.Count is 1 ? Caption : string.Create(CultureInfo.InvariantCulture, $"{Caption} {component + 1}");

    public Func<T, Fin<T>> With(int component, double value) => current => Assigned(current, Read, Set, Measure.Components.Count, [(component, value)]);

    internal static Fin<T> Assigned(T current, Action<T, Span<double>> read, Func<T, ReadOnlySpan<double>, Fin<T>> set, int width, Seq<(int At, double Value)> changes) {
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(width, AllocationMode.Clear);
        Span<double> row = scratch.Span;
        read(current, row);
        foreach ((int at, double value) in changes)
            row[at] = value;
        return set(current, row);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Declarations<T>(T state, UnitsAndTolerances tolerances, bool held, Option<Error> refused, Pool<double> values, Func<Measure, uint> declared) {

    // --- [STATE]

    private readonly List<(string Caption, Measure Measure, int First, Action<T, Span<double>> Read, Func<T, ReadOnlySpan<double>, Fin<T>> Set)> _properties = [];
    private readonly List<Func<T, EditArgument, IO<Func<T, Fin<T>>>>> _edits = [];

    public bool Reads { get; private set; }

    public int Width => _properties is [.., var last] ? last.First + last.Measure.Components.Count : 0;

    public Seq<DeclaredProperty<T>> Properties =>
        toSeq(_properties).Map(held => new DeclaredProperty<T>(held.Caption, held.Measure, state, [.. values.Rows.Slice(held.First, held.Measure.Components.Count)], held.Read, held.Set)).Strict();

    private Unit Read() {
        Reads = true;
        return unit;
    }

    // --- [DECLARATIONS]

    public WidgetState<T> State => new(state, tolerances, held, refused, Read, Property, Edit);

    public Option<WidgetState<TItem>> Each<TItem>(Func<T, Seq<TItem>> items, Func<T, Seq<TItem>, T> set) =>
        items(state).Head.Map(head => new WidgetState<TItem>(head, tolerances, held, refused, Read,
            (caption, measure, read, change) => Property(
                caption,
                measure,
                (whole, written) => Merged(items(whole), read, written),
                (whole, given) => Spread(items(whole), read, change, given.ToArray()).Map(changed => set(whole, changed))),
            run => Edit((whole, given) => items(whole).TraverseM(item => run(item, given)).As().Map<Func<T, Fin<T>>>(changes =>
                current => items(current).Zip(changes).Traverse(static pair => pair.Second(pair.First)).As().Map(changed => set(current, changed))))));

    private uint Property(string caption, Measure measure, Action<T, Span<double>> read, Func<T, ReadOnlySpan<double>, Fin<T>> set) {
        uint first = declared(measure);
        read(state, values.Reserve(measure.Components.Count));
        _properties.Add((caption, measure, (int)first, read, set));
        return first;
    }

    private StateEdit Edit(Func<T, EditArgument, IO<Func<T, Fin<T>>>> run) {
        _edits.Add(run);
        return new StateEdit { Index = (uint)_edits.Count - 1u };
    }

    // --- [STEPS]

    public Func<T, Fin<T>> Stepped(double[] moved, Option<T> original = default) {
        double[]? initial = original.Map(state => {
            double[] baseline = new double[Width];
            _ = Rewritten(state, baseline);
            return baseline;
        }).ValueUnsafe();
        Seq<(Action<T, Span<double>> Read, Func<T, ReadOnlySpan<double>, Fin<T>> Set, int Width, Seq<(int At, double Value)> Changes)> changes =
            toSeq(_properties)
                .Map(property => (property.Read, property.Set, Width: property.Measure.Components.Count,
                    Changes: toSeq(Enumerable.Range(property.First, property.Measure.Components.Count))
                        .Filter(at => !values.Rows[at].Equals(moved[at]) || (initial is not null && !initial[at].Equals(moved[at])))
                        .Map(at => (At: at - property.First, Value: moved[at]))
                        .Strict()))
                .Filter(static property => !property.Changes.IsEmpty)
                .Strict();
        return current => changes.Fold(Fin.Succ(current), static (stepped, property) =>
            stepped.Bind(next => DeclaredProperty<T>.Assigned(next, property.Read, property.Set, property.Width, property.Changes)));
    }

    public IO<Func<T, Fin<T>>> Ran(T current, uint edit, EditArgument given) =>
        IO.lift(toSeq(_edits).At((int)edit).ToFin(Fault.Of(RhinoReason.OutOfRange, edit))).Bind(run => run(current, given));

    public Unit Rewritten(T current, double[] written) {
        _properties.ForEach(property => property.Read(current, written.AsSpan(property.First, property.Measure.Components.Count)));
        return unit;
    }

    // --- [SELECTIONS]

    private static void Merged<TItem>(Seq<TItem> items, Action<TItem, Span<double>> read, Span<double> written) {
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(written.Length, AllocationMode.Clear);
        Span<double> other = scratch.Span;
        read(items[0], written);
        foreach (TItem item in items.Tail) {
            read(item, other);
            for (int at = 0; at < written.Length; at++)
                written[at] = written[at].Equals(other[at]) ? written[at] : RhinoMath.UnsetValue;
        }
    }

    private static Fin<Seq<TItem>> Spread<TItem>(Seq<TItem> items, Action<TItem, Span<double>> read, Func<TItem, ReadOnlySpan<double>, Fin<TItem>> change, double[] given) =>
        items.Traverse(item => Assigned(item, read, change, given)).As();

    private static Fin<TItem> Assigned<TItem>(TItem item, Action<TItem, Span<double>> read, Func<TItem, ReadOnlySpan<double>, Fin<TItem>> change, ReadOnlySpan<double> given) {
        using SpanOwner<double> scratch = SpanOwner<double>.Allocate(given.Length, AllocationMode.Clear);
        Span<double> own = scratch.Span;
        read(item, own);
        for (int at = 0; at < given.Length; at++)
            own[at] = RhinoMath.IsValidDouble(given[at]) ? given[at] : own[at];
        return change(item, own);
    }
}

[SupportedOSPlatform("macos")]
internal abstract unsafe class WidgetPeer : IDisposable {

    // --- [EVENTS]

    internal abstract IO<rasm_rhino_status> On(rasm_rhino_display_event raised);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    protected static rasm_rhino_status Raised(void* context, rasm_rhino_display_event* raised) =>
        Native.Dispatch<WidgetPeer>(context, peer => Session.RunSafe(peer.On(*raised), CancellationToken.None));

    protected static double[] ValuesOf(rasm_rhino_display_event raised) => new ReadOnlySpan<double>(raised.values, (int)raised.value_count).ToArray();

    protected static string TextOf(rasm_rhino_display_event raised) => new ReadOnlySpan<char>(raised.text, (int)raised.text_count).ToString();

    // --- [HOSTS]

    internal static IO<UnitsAndTolerances> Tolerances(WidgetHost host) =>
        IO.lift(() => host.Switch(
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
    Func<Declarations<T>, Widget> lower,
    WidgetHost host,
    bool nativeHost,
    Option<Func<T, IO<RhinoObject>>> shell,
    EnvIO scope,
    AtomHashMap<DisplayImage.Pixels, rasm_rhino_handle> images) : WidgetPeer where T : notnull {

    // --- [STATE]

    private readonly Ref<Option<Owned<rasm_rhino_handle>>> _attached = Ref(Option<Owned<rasm_rhino_handle>>.None);
    private readonly Ref<Peer> _peer = Ref(new Peer(None, None));
    private readonly Lock _buffers = new();
    private DisplayList? _spare;
    private bool _closed;
    private rasm_rhino_handle _handle;

    private sealed record Peer(Option<Accepted> Shown, Option<T> Pressed);

    private sealed record Accepted(T State, Declarations<T> Declared, Option<Error> Refused, DisplayList List);

    private sealed class Candidate(WidgetPeer<T> owner, DisplayList list) : IDisposable {
        private DisplayList? _owned = list;

        public DisplayList List => _owned ?? throw new ObjectDisposedException(nameof(Candidate));

        public void Transfer() => _owned = null;

        public void Dispose() {
            if (Interlocked.Exchange(ref _owned, null) is { } remaining)
                owner.Returned(remaining);
        }
    }

    internal ShownWidget Widget => new(Native.Call<BoundingBox>(typeof(T), (session, bounds) => NativeMethods.rasm_rhino_display_list_bounds_read(session, _handle, bounds))) { Handle = _handle };

    private IO<Accepted> Current => IO.lift(() => _peer.Value.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))));

    private bool Showing(Accepted? frame) => ReferenceEquals(_peer.Value.Shown.Case, frame);

    // --- [LIFECYCLE]

    internal IO<ShownWidget> Added(T initial) =>
        Lowering(initial, held: false, refusal: None, (pending, fresh) =>
            Native.Register(typeof(T), this, (session, context, list) => Registered(session, context, list, pending, fresh)).Map(_ => Widget))
            .Catch(error => IO.lift(Dispose) >> IO.fail<ShownWidget>(error)).As();

    internal IO<Unit> Attached => nativeHost
        ? Products.Replace(_attached, Hosts.Attach(Widget, host)).Scoped(scope).Map(unit)
        : IO.pure(unit);

    public override void Dispose() {
        DisplayList? spare;
        Option<Accepted> shown;
        lock (_buffers) {
            _closed = true;
            spare = _spare;
            _spare = null;
            shown = atomic(() => {
                Peer prior = _peer.Value;
                _peer.Value = new Peer(None, None);
                return prior.Shown;
            });
        }
        spare?.Dispose();
        shown.Iter(static displayed => displayed.List.Dispose());
    }

    private rasm_rhino_status Registered(rasm_rhino_session* session, void* context, rasm_rhino_handle* list, Candidate pending, Accepted fresh) {
        rasm_rhino_status status = fresh.List.Add(session, new rasm_rhino_display_callbacks { on = &Raised, released = &Native.Released, context = context }, list);
        if (status is rasm_rhino_status.done) {
            _handle = *list;
            return Installed(null, pending, fresh) ? status : rasm_rhino_status.declined;
        }
        return status;
    }

    // --- [EVENTS]

    internal override IO<rasm_rhino_status> On(rasm_rhino_display_event raised) =>
        Respond(raised.kind switch {
            rasm_rhino_display_event_kind.moved => new WidgetEvent.Motion(ValuesOf(raised)),
            rasm_rhino_display_event_kind.dropped => new WidgetEvent.Drop(ValuesOf(raised), (nint)raised.replacement),
            rasm_rhino_display_event_kind.ran => new WidgetEvent.Run(raised.edit, new EditArgument(TextOf(raised), Conversions.Present(raised.@object.id), raised.point)),
            rasm_rhino_display_event_kind.canceled => new WidgetEvent.Cancel(),
            rasm_rhino_display_event_kind.transforming => new WidgetEvent.Transforming(raised.xform),
            rasm_rhino_display_event_kind.transformed => new WidgetEvent.Transformed(raised.xform),
            rasm_rhino_display_event_kind.grips_deleted => new WidgetEvent.DeleteGrips(toSeq(new ReadOnlySpan<uint>(raised.parts, (int)raised.part_count).ToArray()), (nint)raised.replacement),
            rasm_rhino_display_event_kind.removed => new WidgetEvent.Residence(new WidgetResidence.Removed(raised.@object.id)),
            rasm_rhino_display_event_kind.detached => new WidgetEvent.Residence(new WidgetResidence.Detached(raised.@object.id)),
        });

    private IO<rasm_rhino_status> Respond(WidgetEvent raised) =>
        raised.Switch(
            motion: moved => Moved(moved.Values),
            drop: dropped => Dropped(dropped.Values, (void**)dropped.Replacement),
            run: ran => Committed(at => at.Declared.Ran(at.State, ran.Edit, ran.Argument)),
            cancel: _ => Canceled,
            transforming: changing => binding.Transforming.Traverse(send => send(changing.Matrix)).As().Map(static _ => rasm_rhino_status.done),
            transformed: changed => binding.Transformed.Match(
                Some: transform => Committed(_ => IO.pure<Func<T, Fin<T>>>(state => transform(state, changed.Matrix))),
                None: static () => IO.pure(rasm_rhino_status.done)),
            deleteGrips: deleted => Deleted(deleted.Parts, (void**)deleted.Replacement),
            residence: residence => Residence(residence.Event));

    private IO<rasm_rhino_status> Residence(WidgetResidence raised) =>
        IO.pure(raised).Bind(eventArgs => binding.ResidenceChanged.Traverse(send => send(eventArgs)).As())
            .Finally(when(raised is WidgetResidence.Removed, IO.lift(scope.Dispose)).As())
            .Map(static _ => rasm_rhino_status.done);

    private IO<rasm_rhino_status> Moved(double[] values) =>
        from marked in _peer.Exchange(static peer => peer with { Pressed = peer.Pressed | peer.Shown.Map(static shown => shown.State) })
        from at in IO.lift(marked.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
        from valid in IO.lift(Fault.Unless(values.Length == at.List.Values.Rows.Length, RhinoReason.Mismatched, typeof(T)))
        let change = at.Declared.Stepped(values)
        from answer in change(at.State).Match(
            Succ: next =>
                from installed in at.Declared.Reads || at.Refused.IsSome ? Lowered(at, next, held: true) : Updated(at, next, values)
                from written in installed.Traverse(_ => Edited(new Edit<Func<T, Fin<T>>>.Changed(Applies: false, change))).As()
                select installed.IsSome ? rasm_rhino_status.done : rasm_rhino_status.declined,
            Fail: error => Refusing(at, error, held: true))
        select answer;

    private IO<rasm_rhino_status> Dropped(double[] values, void** replacement) =>
        from finished in _peer.Exchange(static peer => peer with { Pressed = None })
        from at in IO.lift(finished.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
        let original = finished.Pressed.IfNone(at.State)
        from outcome in OrRestored(at, original,
            from valid in IO.lift(Fault.Unless(values.Length == at.List.Values.Rows.Length, RhinoReason.Mismatched, typeof(T)))
            let change = at.Declared.Stepped(values, finished.Pressed)
            from next in IO.lift(change(original))
            from installed in Lowered(at, next, held: false)
            from written in installed.Traverse(shown => OrRestored(shown, original,
                IO.pure(next).Bind(state => shell.Filter(_ => replacement is not null).Match(
                    Some: construct => Replaced(construct(state), replacement),
                    None: () => Edited(new Edit<Func<T, Fin<T>>>.Changed(Applies: true, change)))))).As()
            select installed.IsSome ? rasm_rhino_status.done : rasm_rhino_status.declined)
        select outcome;

    private IO<rasm_rhino_status> Canceled =>
        from finished in _peer.Exchange(static peer => peer with { Pressed = None })
        from restored in finished.Shown.Bind(shown => finished.Pressed.Map(state => Lowered(shown, state, held: false)))
            .Traverse(static restore => restore).As().Finally(Edited(new Edit<Func<T, Fin<T>>>.Cancel()))
        select rasm_rhino_status.done;

    private IO<rasm_rhino_status> Committed(Func<Accepted, IO<Func<T, Fin<T>>>> step) =>
        from at in Current
        from stepped in step(at).Map(change => change(at.State).Map(next => (Change: change, Next: next)))
            | @catch(static error => error.IsExpected, static error => IO.pure(Fin.Fail<(Func<T, Fin<T>> Change, T Next)>(error)))
        from answer in stepped.Match(
            Succ: moved =>
                from installed in Lowered(at, moved.Next, held: false)
                from written in installed.Traverse(shown => OrRestored(shown, at.State, Edited(new Edit<Func<T, Fin<T>>>.Changed(Applies: true, moved.Change)))).As()
                select installed.IsSome ? rasm_rhino_status.done : rasm_rhino_status.declined,
            Fail: error => Refusing(at, error, held: false))
        select answer;

    private IO<Unit> Edited(Edit<Func<T, Fin<T>>> edit) => IO.pure(edit).Bind(binding.Edited);

    private IO<TResult> OrRestored<TResult>(Accepted shown, T state, IO<TResult> written) =>
        written.Catch(error => Lowered(shown, state, held: false) >> IO.fail<TResult>(error)).As();

    private IO<rasm_rhino_status> Refusing(Accepted at, Error error, bool held) =>
        at.Refused == Some(error)
            ? IO.pure(rasm_rhino_status.declined)
            : Lowered(at, at.State, held, refusal: Some(error)).Map(static _ => rasm_rhino_status.declined);

    // --- [CHANGES]

    internal IO<Unit> Refreshed =>
        (from next in binding.Read
         from peer in IO.lift(() => _peer.Value)
         from at in IO.lift(peer.Shown.ToFin(Fault.Of(RhinoReason.Missing, typeof(T))))
         let held = peer.Pressed.IsSome
         from installed in Lowered(at, next, held, held ? at.Refused : None, animate: !held)
         select unit).OnUiThread();

    internal IO<Unit> Detached => Refreshed >> Attached;

    // --- [LOWERING]

    private IO<Option<Accepted>> Lowered(Accepted at, T next, bool held, Option<Error> refusal = default, bool animate = false) {
        IO<Option<Accepted>> install = Lowering(next, held, refusal, (pending, fresh) =>
            Native.Find<Unit>(typeof(T), (session, _) => {
                if (!Showing(at))
                    return rasm_rhino_status.declined;
                rasm_rhino_status status = fresh.List.Define(session, _handle, at.List, Conversions.Present(animate, fresh.Declared.Width));
                return status is rasm_rhino_status.done && !Installed(at, pending, fresh) ? rasm_rhino_status.declined : status;
            }).Map(installed => installed.Map(_ => fresh)));
        return IO.lift(() => Showing(at)).Bind(showing => showing ? install : IO.pure(Option<Accepted>.None));
    }

    private IO<TResult> Lowering<TResult>(T next, bool held, Option<Error> refusal, Func<Candidate, Accepted, IO<TResult>> cross) =>
        IO.lift(Rented).Bracket(
            Use: pending =>
                from tolerances in Tolerances(host)
                from presence in binding.Presence
                from fresh in IO.lift(() => new Declarations<T>(next, tolerances, held, refusal, pending.List.Values, pending.List.Declared))
                from widget in IO.lift(() => lower(fresh))
                from lowered in pending.List.Lowered(widget, presence, host, Stated(fresh))
                from crossed in cross(pending, new Accepted(next, fresh, refusal, pending.List))
                select crossed,
            Fin: pending => IO.lift(pending.Dispose)).Scoped(scope);

    private rasm_rhino_presence_flags Stated(Declarations<T> fresh) => binding.Follows || fresh.Reads ? rasm_rhino_presence_flags.follows : default;

    private bool Installed(Accepted? at, Candidate pending, Accepted next) {
        lock (_buffers) {
            if (_closed || !Showing(at))
                return false;
            _ = atomic(() => _peer.Value = _peer.Value with { Shown = Some(next) });
            pending.Transfer();
        }
        if (at is not null)
            Returned(at.List);
        return true;
    }

    private Candidate Rented() {
        DisplayList list;
        lock (_buffers) {
            ObjectDisposedException.ThrowIf(_closed, this);
            list = _spare ?? new DisplayList(images);
            _spare = null;
        }
        var pending = new Candidate(this, list);
        try {
            list.Clear();
            return pending;
        } catch {
            pending.Dispose();
            throw;
        }
    }

    private void Returned(DisplayList list) {
        lock (_buffers) {
            if (!_closed && _spare is null) {
                _spare = list;
                return;
            }
        }
        list.Dispose();
    }

    // --- [CROSSING]

    private IO<Option<Accepted>> Updated(Accepted at, T next, double[] values) {
        Accepted updated = at with { State = next };
        return Native.Find<Unit>(typeof(T), (session, _) => {
            if (!Showing(at))
                return rasm_rhino_status.declined;
            _ = at.Declared.Rewritten(next, values);
            rasm_rhino_status status = DisplayList.SetValues(session, _handle, values.AsSpan(0, at.Declared.Width), default);
            if (status is not rasm_rhino_status.done)
                return status;
            lock (_buffers) {
                if (!Showing(at))
                    return rasm_rhino_status.declined;
                at.List.Values.Clear();
                values.AsSpan().CopyTo(at.List.Values.Reserve(values.Length));
                _ = atomic(() => _peer.Value = _peer.Value with { Shown = Some(updated) });
            }
            return status;
        }).Map(installed => installed.Map(_ => updated));
    }

    private IO<rasm_rhino_status> Deleted(Seq<uint> parts, void** replacement) =>
        binding.GripsDeleted.Match(
            Some: remove => shell.Filter(_ => replacement is not null).Match(
                Some: construct =>
                    from at in Current
                    from state in IO.lift(remove(at.State, parts))
                    from written in Replaced(construct(state), replacement)
                    select rasm_rhino_status.done,
                None: () => Committed(_ => IO.pure<Func<T, Fin<T>>>(state => remove(state, parts)))),
            None: static () => IO.pure(rasm_rhino_status.declined));

    private IO<Unit> Replaced(IO<RhinoObject> construct, void** replacement) =>
        construct.Bracket(
            Use: made => IO.lift(() => host is WidgetHost.Grips grips && OwnedPointer(made) is var native && native != 0 && made.RuntimeSerialNumber is > 0u and var serial
                ? Transfer(grips.Document.Objects, made, serial, native, replacement)
                : Fin.Fail<Unit>(Fault.Of(RhinoReason.Invalid, made.GetType()))).OnUiThread(),
            Fin: made => IO.lift(() => {
                if (OwnedPointer(made) is not 0)
                    made.Dispose();
            }).OnUiThread()).Uninterruptible();

    private static Fin<Unit> Transfer(ObjectTable objects, RhinoObject made, uint serial, nint native, void** replacement) {
        try {
            Track(objects, serial, made, native);
        } catch {
            if (Tracked(objects) is { } tracked && tracked.TryGetValue(serial, out RhinoObject? found) && ReferenceEquals(found, made))
                tracked.Remove(serial);
            throw;
        }
        ObjectSerial(made) = serial;
        OwnedPointer(made) = 0;
        GC.SuppressFinalize(made);
        *replacement = (void*)native;
        return unit;
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "AddCustomObjectForTracking")]
    private static extern void Track(ObjectTable objects, uint serial, RhinoObject made, nint native);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_custom_objects")]
    private static extern ref SortedList<uint, RhinoObject>? Tracked(ObjectTable objects);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_pRhinoObject")]
    private static extern ref nint OwnedPointer(RhinoObject made);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_rhinoobject_serial_number")]
    private static extern ref uint ObjectSerial(RhinoObject made);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Hosts {

    // --- [SHOWING]

    [SupportedOSPlatform("macos")]
    public static IO<ShownWidget> Show<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition, WidgetHost host) where T : notnull =>
        Hosted(binding, fresh => definition(fresh.State), host, None).Map(static held => held.Widget);

    [SupportedOSPlatform("macos")]
    public static IO<T> Preview<T>(RhinoDoc doc, Point3d seed, Func<Point3d, Widget> preview, Func<Seq<PointHandler>, IO<T>> prompt) =>
        (from cursor in atomIO(seed)
         from shown in Hosted(new WidgetBinding<Point3d>(cursor.ValueIO, static _ => IO.pure(unit)) { Changed = Some(Subscriptions.Changed(cursor).Signal) },
             fresh => preview(fresh.State.Value), new WidgetHost.Overlay { Document = Some(doc) }, None, attach: false)
         from step in prompt([
             PointHandler.MouseMove(args => writeIO(cursor, args.Point).Map(static _ => unit)),
             PointHandler.DynamicDraw(args => shown.Widget.Draw(args.Display))])
         select step).Bracket();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Focus(RhinoDoc doc) =>
        Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => NativeMethods.rasm_rhino_host_focus(session, doc.RuntimeSerialNumber));

    [SupportedOSPlatform("macos")]
    public static IO<T> Edit<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        (from held in IO.lift(() => Ref(initial))
         from shown in Show(
             new WidgetBinding<T>(IO.lift(() => held.Value), edit => edit.Applied.Traverse(change => IO.lift(() => atomic(() => change(held.Value).Map(next => held.Value = next)))).As().Map(static _ => unit)),
             definition,
             new WidgetHost.Overlay { Document = Some(doc) })
         from dragged in Native.Find<Unit>(doc.RuntimeSerialNumber, (session, _) => NativeMethods.rasm_rhino_input_list_drag(session, shown.Handle, doc.RuntimeSerialNumber))
         from value in dragged.Match(Some: _ => IO.lift(() => held.Value), None: static () => IO.fail<T>(Errors.Cancelled))
         select value).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Hosted<T>(
        WidgetBinding<T> binding,
        Func<Declarations<T>, Widget> lower,
        WidgetHost host,
        Option<Func<T, IO<RhinoObject>>> shell,
        bool attach = true) where T : notnull =>
        from owned in Products.Owned(
            from scope in IO.env
            from initial in binding.Read
            from peer in IO.lift(() => new WidgetPeer<T>(binding, lower, host, attach, shell, scope, AtomHashMap<DisplayImage.Pixels, rasm_rhino_handle>()))
            from widget in peer.Added(initial)
            from hosted in peer.Attached
            from changed in binding.Changed.Traverse(signal => signal.Attach(_ => peer.Refreshed)).As()
            from themed in HostTheme.Changed.Attach(_ => peer.Refreshed)
            from properties in Documents.PropertiesChanged.Attach(_ => peer.Refreshed)
            from recreated in host.Switch(
                peer,
                overlay: static (_, _) => IO.pure(unit),
                objectHost: static (held, objectHost) => Opened(objectHost.Document).Attach(_ => held.Detached),
                phantom: static (held, phantom) => Subscriptions.Merged(Opened(phantom.Document), Scaled(phantom.Document)).Attach(_ => held.Detached),
                grips: static (_, _) => IO.pure(unit))
            select (Peer: peer, Widget: widget))
        select (owned.Value.Widget, owned.Value.Peer.Refreshed);

    private static HostEvent<Unit> Opened(RhinoDoc doc) =>
        Subscriptions.On<DocumentOpenEventArgs>(static h => RhinoDoc.EndOpenDocument += h, static h => RhinoDoc.EndOpenDocument -= h)
            .Documents().In(doc.RuntimeSerialNumber).Choose(static opened => Conversions.Present(!opened.Merge && !opened.Reference, unit));

    private static HostEvent<Unit> Scaled(RhinoDoc doc) =>
        Subscriptions.On<UnitsChangedWithScalingEventArgs>(static h => RhinoDoc.UnitsChangedWithScaling += h, static h => RhinoDoc.UnitsChangedWithScaling -= h)
            .Documents(static args => args.DocumentSerialNumber).In(doc.RuntimeSerialNumber).Signal;

    // --- [ATTACHING]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint AttributePointer(CommonObject attributes);

    [SupportedOSPlatform("macos")]
    internal static IO<rasm_rhino_handle> Attach(ShownWidget shown, WidgetHost host) =>
        Native.Acquire(host, (session, attached) => host.Switch(
            (Session: (nint)session, List: shown.Handle, Out: (nint)attached),
            overlay: static (state, held) => Add((rasm_rhino_session*)state.Session, state.List, rasm_rhino_host_kind.overlay, new() {
                overlay = new() {
                    viewport = held.Viewport.IfNone(Guid.Empty),
                    owner = held.Owner.IfNone(Guid.Empty),
                    document = held.Document.Map(static doc => doc.RuntimeSerialNumber).IfNone(0u),
                },
            }, (rasm_rhino_handle*)state.Out),
            objectHost: static (state, held) => {
                fixed (Guid* ids = held.Associated.AsSpan()) {
                    rasm_rhino_status status = Add((rasm_rhino_session*)state.Session, state.List, rasm_rhino_host_kind.widget, new() {
                        widget = new() {
                            associated = ids,
                            associated_count = (nuint)held.Associated.Count,
                            attributes = (void*)held.Attributes.Map(static attributes => AttributePointer(attributes)).IfNone(nint.Zero),
                            document = held.Document.RuntimeSerialNumber,
                            follows = held.Follows,
                        },
                    }, (rasm_rhino_handle*)state.Out);
                    GC.KeepAlive(held.Attributes);
                    return status;
                }
            },
            phantom: static (state, held) => Add((rasm_rhino_session*)state.Session, state.List, rasm_rhino_host_kind.phantom, new() { phantom = held.Document.RuntimeSerialNumber }, (rasm_rhino_handle*)state.Out),
            grips: static (state, held) => Add((rasm_rhino_session*)state.Session, state.List, rasm_rhino_host_kind.grips, new() { grips = new() { document = held.Document.RuntimeSerialNumber, id = held.Object } }, (rasm_rhino_handle*)state.Out)));

    [SupportedOSPlatform("macos")]
    internal static rasm_rhino_status Add(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_host_kind kind, rasm_rhino_host_data data, rasm_rhino_handle* attached) {
        rasm_rhino_host host = new() { data = data, kind = kind };
        return NativeMethods.rasm_rhino_host_add(session, list, &host, attached);
    }

    // --- [FOLLOWING]

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Follow<T>(ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        Documents.Following(doc =>
            from scope in IO.env
            from handles in IO.lift(static () => Ref(HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>()))
            from panel in IO.lift(static () => Ref(Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>.None))
            let synced = Synced(doc, objects, definition, handles, panel).Scoped(scope)
            from watched in Subscriptions.Merged(Selections(doc), Replaced(doc).Signal).Coalesced(static _ => unit, static _ => unit).Attach(_ => synced)
            from first in synced
            select unit);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Synced<T>(
        RhinoDoc doc,
        ObjectDefinition<T> objects,
        Func<WidgetState<T>, Widget> definition,
        Ref<HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> handles,
        Ref<Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> panel) where T : notnull =>
        from selected in IO.lift(() => Selected(doc, objects))
        let shown = handles.Value
        from removed in Products.Each(toSeq(shown.Keys).Filter(id => !selected.Exists(held => held.Id == id)).Map(id => Products.Clear(handles, id)))
        from added in Products.Each(selected.Filter(held => !shown.ContainsKey(held.Id)).Map(held => Products.Replace(handles, held.Id, Handled(doc, objects, definition, held.Id))))
        from paneled in selected.IsEmpty
            ? Products.Clear(panel)
            : panel.Value.Match(Some: static held => held.Value.Refreshed, None: () => Products.Replace(panel, Paneled(doc, objects, definition)).Map(static _ => unit))
        select unit;

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Handled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition, Guid owner)
        where T : notnull =>
        Hosted(
            WidgetBinding<T>.Of(
                IO.lift(() => Conversions.Required(doc.Objects.FindId(owner)).Bind(objects.State)),
                state => Written(doc, objects, Seq((owner, state)))) with {
                Changed = Some(Replaced(doc).Choose(id => Conversions.Present(id == owner, unit))),
            },
            fresh => definition(fresh.State) with { Panels = [] },
            new WidgetHost.Grips(doc, owner),
            Some<Func<T, IO<RhinoObject>>>(state => objects.Construct(doc, state)));

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Paneled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        Hosted(
            WidgetBinding<Seq<(Guid Id, T State)>>.Of(IO.lift(() => Selected(doc, objects)), selection => Written(doc, objects, selection)),
            fresh => fresh.Each(
                    static selection => selection.Map(static held => held.State),
                    static (selection, states) => selection.Zip(states).Map(static pair => (pair.First.Id, pair.Second)))
                .Map(definition)
                .IfNone(Widget.Empty) with { Parts = [] },
            new WidgetHost.Overlay { Document = Some(doc) },
            None);

    public static IO<Seq<Guid>> MorphSelectedGrips(RhinoDoc doc, SpaceMorph morph) =>
        (from moves in IO.lift(() => Products.Each(toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true).OfType<GripObject>()), (grip, _) =>
             from owner in Conversions.Required(grip.Owner, subject: grip.OwnerId)
             let previous = grip.CurrentLocation
             let next = morph.MorphPoint(previous)
             from valid in Fault.Unless(next.IsValid, RhinoReason.Invalid, (owner.Id, grip.Index))
             select (Owner: owner, Grip: grip, Previous: previous, Next: next)))
         let owners = moves.Filter(static move => move.Previous != move.Next).ToLookup(static move => move.Owner.Id)
         let update = toSeq(owners).TraverseM(members =>
             IO.lift(() => {
                 toSeq(members).Iter(static move => move.Grip.Move(move.Next));
                 return Conversions.Required(doc.Objects.GripUpdate(members.First().Owner, deleteOriginal: true), subject: members.Key).Map(static updated => updated.Id);
             }).Catch(error => IO.lift(() => toSeq(members).Iter(static move => move.Grip.Move(move.Previous))) >> IO.fail<Guid>(error)).As()).As()
         from changed in owners.Count is 0
             ? IO.pure(Seq<Guid>())
             : Commits.Commit(doc, "Morph selected grips", new RedrawPolicy.AllViews(Deferred: true), update).Map(static committed => committed.Value)
         select changed).OnUiThread();

    private static Seq<(Guid Id, T State)> Selected<T>(RhinoDoc doc, ObjectDefinition<T> objects) where T : notnull =>
        toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true))
            .Map(static held => held is GripObject grip ? grip.OwnerId : held.Id)
            .Distinct()
            .Choose(id => Optional(doc.Objects.FindId(id)).Bind(owner => objects.State(owner).ToOption()).Map(state => (id, state)))
            .Strict();

    private static IO<Unit> Written<T>(RhinoDoc doc, ObjectDefinition<T> objects, Seq<(Guid Id, T State)> states) where T : notnull =>
        Commits.Commit(doc, objects.Codec.Name, new RedrawPolicy.AllViews(Deferred: true), states.TraverseM(held =>
                from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(held.Id)))
                from current in IO.lift(objects.State(owner))
                from edited in unless(current.Equals(held.State), objects.Edit(doc, owner, _ => held.State)).As()
                select unit).As())
            .Map(static _ => unit);

    private static HostEvent<Unit> Selections(RhinoDoc doc) =>
        Subscriptions.Merged(
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal,
            Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal,
            Subscriptions.On<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal);

    [SupportedOSPlatform("macos")]
    private static HostEvent<Guid> Replaced(RhinoDoc doc) =>
        Subscriptions.Objects.Of<ObjectEvent.Replaced>().Documents(static replaced => replaced.Added.Document).In(doc.RuntimeSerialNumber).Choose(static replaced => Some(replaced.Added.Id));

    // --- [ROWS]

    public static ControlRows Rows<T>(WidgetBinding<T> binding, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        new(scope =>
            from state in binding.Read
            from tolerances in IO.lift(scope.Document.Match(Some: static doc => doc, None: static () => Conversions.Required(RhinoDoc.ActiveDoc)).Map(Space.Model.Read))
            from presence in binding.Presence
            select Declare(state, tolerances, definition)
                .Map((property, position) => property.Measure.Components.Map((component, at) => Field(binding, property, component, at, tolerances) with {
                    Enabled = Conversions.Present(!presence.Enabled || presence.Locked.Exists(locked => locked == position), new RowRule(static _ => IO.pure(value: false))),
                }))
                .Bind(static rows => rows)
                .Strict()) {
            Signals = _ => IO.pure(binding.Changed.ToSeq()),
        };

    private static Row Field<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, MeasureComponent component, int at, UnitsAndTolerances units) where T : notnull =>
        component.Format.Switch(
            (Binding: binding, Property: property, Component: component, At: at, Units: units),
            length: static (held, _) => Row.Of(held.Property.Captioned(held.At), Values.Distance(
                Some(Quantities.From(held.Property.Values[held.At], held.Units.LengthUnit)),
                Quantities.From(held.Component.Range.Low, held.Units.LengthUnit),
                Quantities.From(held.Component.Range.High, held.Units.LengthUnit),
                Space.Model,
                edit => Sent(held.Binding, held.Property, held.At, edit.Mapped(length => Quantities.As(length, held.Units.LengthUnit))))),
            angle: static (held, _) => Numbered(held.Binding, held.Property, held.Component, held.At),
            number: static (held, _) => Numbered(held.Binding, held.Property, held.Component, held.At),
            split: static (held, _) => Numbered(held.Binding, held.Property, held.Component, held.At),
            item: static (held, item) => Listed(held.Binding, held.Property, item, held.At));

    private static Row Listed<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, ValueFormat.Item item, int at) where T : notnull =>
        property.Measure is Measure<bool> && item.Labels.Count is 2
            ? Row.Of(property.Captioned(at), Values.Check(Some(property.Values[at] is not 0d), edit => Sent(binding, property, at, edit.Mapped(static flag => flag ? 1d : 0d))))
            : Row.Of(property.Captioned(at), Values.Choice(
                Some((int)Math.Round(property.Values[at], MidpointRounding.ToEven)),
                item.Labels.Map(static (label, index) => new ChoiceItem<int>(index, label)),
                edit => Sent(binding, property, at, edit.Mapped(static index => (double)index))));

    private static Row Numbered<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, MeasureComponent component, int at) where T : notnull =>
        component.Displayed switch {
            var (range, shown, held) => Row.Of(property.Captioned(at), Values.Number(Some(shown(property.Values[at])), range, edit => Sent(binding, property, at, edit.Mapped(held)))),
        };

    private static IO<Unit> Sent<T>(WidgetBinding<T> binding, DeclaredProperty<T> property, int at, Edit<double> edit) where T : notnull =>
        binding.Edited(edit.Mapped(value => property.With(at, value)));

    // --- [PROMPTS]

    private const string Finished = "Press Enter when done";

    public static IO<T> Prompt<T>(RhinoDoc doc, T initial, Func<WidgetState<T>, Widget> definition) where T : notnull =>
        Getters.Stages<T, T>(initial, (state, transitions) =>
            from tolerances in IO.lift(() => Space.Model.Read(doc))
            from step in Getters.Choice(doc, new GetterRequest<GetOption, StageStep<T, T>>(Finished) {
                Accept = transitions.Accept with { Nothing = Some(new NothingEntry<StageStep<T, T>>(None, transitions.Done(state))) },
                Options = Declare(state, tolerances, definition).Bind(property => property.Measure.Components.Map((component, at) =>
                    OptionSpec.Of(property.Captioned(at), Typed(property.Measure, component), property.Values[at], value => property.With(at, value)(state).Match(Succ: transitions.Advance, Fail: transitions.Retry)))),
            })
            select step);

    private static OptionType<double> Typed(Measure measure, MeasureComponent component) =>
        component.Format.Switch(
            (Measure: measure, Component: component),
            length: static (held, _) => Ranged(held.Measure, held.Component),
            angle: static (held, _) => Ranged(held.Measure, held.Component),
            number: static (held, _) => Ranged(held.Measure, held.Component),
            split: static (held, _) => Ranged(held.Measure, held.Component),
            item: static (held, item) => Picked(held.Measure, item));

    private static OptionType<double> Picked(Measure measure, ValueFormat.Item item) =>
        measure is Measure<bool> && item.Labels.Count is 2
            ? OptionType.Toggle(new LabelPair(item.Labels[0], item.Labels[1])).Map(static flag => flag ? 1d : 0d, static value => value is not 0d)
            : OptionType.List(toSeq(Enumerable.Range(0, item.Labels.Count)), index => item.Labels[index]).Map(static index => (double)index, static value => (int)Math.Round(value, MidpointRounding.ToEven));

    private static OptionType<double> Ranged(Measure measure, MeasureComponent component) =>
        measure is Measure<int>
            ? OptionType.Integer(Whole(component.Range.Low), Whole(component.Range.High)).Map(static count => (double)count, static value => (int)Math.Round(value, MidpointRounding.ToEven))
            : component.Displayed switch {
                var (range, shown, held) => OptionType.Number(
                    Conversions.Present(range.Low > double.MinValue, range.Low),
                    Conversions.Present(range.High < double.MaxValue, range.High)).Map(held, shown),
            };

    private static Option<int> Whole(double bound) => Optional(bound).Filter(static held => held is >= int.MinValue and <= int.MaxValue).Map(static held => (int)held);

    // --- [DECLARATIONS]

    public static Seq<DeclaredProperty<T>> Declare<T>(T state, UnitsAndTolerances tolerances, Func<WidgetState<T>, Widget> definition) where T : notnull {
        using Pool<double> values = new(rasm_rhino_display_pool.values);
        Declarations<T> declarations = new(state, tolerances, held: false, refused: None, values, _ => (uint)values.Rows.Length);
        _ = definition(declarations.State);
        return declarations.Properties;
    }
}
