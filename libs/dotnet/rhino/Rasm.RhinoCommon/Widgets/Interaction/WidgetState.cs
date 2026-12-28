using System.Collections.Generic;
using System.Globalization;
using System.Linq.Expressions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Motion;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PointerObservation { None, Viewport, Position }

public sealed record StateEdit(Func<Seq<ObjRef>, Point3d, Option<Guid>, IO<Unit>> Invoke) {
    public StateEdit(Func<Seq<ObjRef>, Point3d, IO<Unit>> run) : this((picked, at, _) => run(picked, at)) { }

    public IO<Unit> Ran(Seq<ObjRef> picked, Point3d at) => Invoke(picked, at, None);

    public static StateEdit Enter<T>(RhinoDoc document, Bound<T> field) where T : notnull
        => new((_, _) =>
            from _ in Writable(field)
            let basis = field.InBaseCoordinates()
            from entered in Prompt.Of(field.Name, new ValueRequest<T>(basis.Domain) { Default = basis.Value }).Ask(document)
            from written in entered.GotDefault ? unitIO : basis.Write(EditPhase.Commit, entered.Value)
            select written);

    public static StateEdit Gumball<T>(RhinoDoc document, Bound<T> field, Func<T, IO<GumballRequest>> request, Func<T, GumballMove, Fin<T>> change,
        Option<Func<T, Widget>> preview = default) where T : notnull
        => new((_, _, viewport) =>
            from _ in Writable(field)
            from initial in IO.lift(field.Value.ToFin(Fault.Of(RhinoReason.Missing, field.Key)))
            from asked in request(initial)
            let scoped = InViewport(asked, viewport) with {
                Preview = preview.Map<Func<GumballMove, Widget>>(show => move => asked.Preview.Map(draw => draw(move)).IfNone(Widget.Empty)
                    + change(initial, move).Map(show).IfFail(Widget.Empty)) | asked.Preview,
            }
            from moved in Prompt.Of(field.Name, scoped).Ask(document)
            from written in moved.Resting ? unitIO : field.Edited(new Edit<T>(EditPhase.Commit, current =>
                EqualityComparer<T>.Default.Equals(current, initial) ? change(initial, moved) : Fault.Of(RhinoReason.Taken, field.Key)))
            select written);

    public static StateEdit ControlPoints(RhinoDoc document, string name, IO<Seq<GripReference>> source,
        GripCommit publication = GripCommit.InPlace, Option<Func<GripObject, IO<GumballRequest>>> request = default,
        Option<Func<Committed<GripPublication>, IO<Unit>>> published = default)
        => new((_, _, viewport) => (
            from references in source
            from addresses in Grips.Capture(document, references)
            from primary in IO.lift(addresses.Head.ToFin(Fault.Of(RhinoReason.Missing, name)))
            from same in IO.lift(() => Fault.Unless(addresses.ForAll(address => address.OwnerSerial == primary.OwnerSerial), RhinoReason.Mismatched, references))
            from grips in addresses.MapM(address => address.Find(document))
            let origins = grips.Map(static grip => grip.CurrentLocation).Strict()
            let grip = grips[0]
            from asked in request.Match(Some: prepare => prepare(grip), None: () => GumballRequest.ForGrip(grip))
            from move in Prompt.Of(name, InViewport(asked, viewport)).Ask(document)
            from transform in IO.lift(() => move switch { { Resting: true } or { Relocating: true } => Fin.Succ(Option<Transform>.None),
                {
                    Action: GumballAction.Translate or GumballAction.Rotate or GumballAction.Scale,
                    Delta: { IsValid: true } affine, Edits: GumballEdits.None or GumballEdits.Copy
                } => Conversions.Present(!affine.IsIdentity, affine),
                _ => Fault.Of(RhinoReason.Unsupported, (move.Action, move.Edits)),
            })
            let mode = publication is GripCommit.InPlace && move.Edits is GumballEdits.Copy ? GripCommit.Copies : publication
            from written in transform.Traverse(affine => (
                from receipt in Grips.PublishMotion(document, addresses.Map<GripReference>(static address => address), affine,
                    GripOrigin.Current, mode, name, new Redraw.AllViews(), expectedCurrent: Some(origins))
                from sent in published.Map(send => send(receipt)).IfNone(unitIO)
                from accepted in receipt.Value.Refusal.Match(Some: IO.fail<Unit>, None: () => unitIO)
                select accepted).Uninterrupted).As()
            select unit).OnMainThread);

    private static GumballRequest InViewport(GumballRequest asked, Option<Guid> viewport)
        => asked with { Viewport = viewport.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)) | asked.Viewport };

    private static IO<Unit> Writable(Bound field) => IO.lift(Fault.Unless(field.Settable, RhinoReason.Declined, field.Key));
}

internal sealed class WidgetHistory {
    private sealed record Timeline(HashMap<Key, object> Current, HashMap<uint, HashMap<Key, object>> Before, Seq<UndoRecordEntry> Undoable);

    private sealed record SnapshotOf(Bound Bound) : IShapeReader<Option<object>> {
        public Option<object> Read<T>() where T : notnull => ((Bound<T>)Bound).Value.Map(static value => (object)value);
    }

    private readonly Atom<Timeline> _timeline = Atom(new Timeline(default, default, default));

    internal IO<Unit> Watch(RhinoDoc document) {
        IO<Unit> recorded = from records in UndoRecords.Read(document)
                            let standing = toHashSet((records.Undoable + records.Redoable).Map(static entry => entry.SerialNumber)
                                + records.Open.Map(static open => open.SerialNumber).ToSeq())
                            from changed in Change(held => held with {
                                Undoable = records.Undoable,
                                Before = held.Before.Filter((serial, _) => standing.Contains(serial)),
                            })
                            select changed;
        return recorded >> DocumentEvents.UndoRedone.In(document).Within(raised => raised.Change switch { { IsEndRecording: true } or { IsEndUndo: true } or { IsEndRedo: true } or { IsPurgeRecord: true } => recorded,
            { IsBeginRecording: true } begun => Change(held => held with { Before = held.Before.AddOrUpdate(begun.UndoSerialNumber, held.Current) }),
            _ => unitIO,
        });

        IO<Unit> Change(Func<Timeline, Timeline> update) => _timeline.SwapIO(update).Map(static _ => unit);
    }

    internal Seq<(object Value, UndoRecordEntry Record, StateEdit Press)> Read(RhinoDoc document, Bound bound, bool held) {
        Option<object> snapshot = held ? None : bound.Read(new SnapshotOf(bound));
        Timeline timeline = held ? _timeline.Value : _timeline.Swap(state => state with {
            Current = snapshot.Map(current => state.Current.AddOrUpdate(bound.Key, current)).IfNone(() => state.Current.Remove(bound.Key)),
        });
        return timeline.Undoable.Choose(record => timeline.Before.Find(record.SerialNumber).Bind(values => values.Find(bound.Key))
            .Map(value => (value, record, new StateEdit((_, _) => UndoRecords.Move(document, record).Map(unit))))).Strict();
    }
}

internal sealed class WidgetMotion(HashMap<Key, object> prior, Option<NodaTime.Duration> time = default, bool keyframed = false) {
    private sealed record RunningCycle(MotionCycle Cycle, NodaTime.Duration Start);
    private sealed record Transition<T>(TimingCurve Curve, Animation<T> Motion) where T : notnull, IInterpolated<T>;
    private (HashMap<Key, object> Channels, LanguageExt.HashSet<Key> Moving) _drawn;

    internal HashMap<Key, object> Channels => _drawn.Channels;
    internal bool Moving => !_drawn.Moving.IsEmpty;
    internal NodaTime.Duration Now => time.IfNone(NodaTime.Duration.Zero);
    internal bool Keyframed { get; } = keyframed;

    internal MotionSample<T> Sample<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at, Func<T, bool>? accepts) where T : notnull, IInterpolated<T>
        => (Keyframed ? None : at | time).Match(
            Some: now => Retargeted(key, target, now, curve, at.IsNone, accepts),
            None: () => new MotionSample<T>(key, target, NodaTime.Duration.Zero, 0d));

    internal static MotionSample<T> Sample<T>(Key key, Animation<T> motion, NodaTime.Duration at) where T : notnull, IInterpolated<T>
        => at < motion.Start ? new(key, motion.From, NodaTime.Duration.Zero, 0d)
            : new(key, motion.At(at), motion.Elapsed(at), motion.Velocity(at));

    internal Option<T> Destination<T>(Key key) where T : notnull, IInterpolated<T>
        => Previous<Transition<T>>(key).Map(static held => held.Motion.To);

    private MotionSample<T> Retargeted<T>(Key key, T target, NodaTime.Duration now, TimingCurve curve, bool followClock, Func<T, bool>? accepts) where T : notnull, IInterpolated<T> {
        Animation<T> motion = Previous<Transition<T>>(key).Map(held => held.Motion.Retargeted(target, now, curve, retime: held.Curve != curve))
            .Filter(moved => accepts?.Invoke(Sample(key, moved, now).Value) is not false).IfNone(() => new Animation<T>(target, target, now, curve));
        if (followClock)
            Keep(key, new Transition<T>(curve, motion), !motion.Settled(now));
        return Sample(key, motion, now);
    }

    internal Option<Fraction> Sample(Key key, MotionCycle cycle, Option<NodaTime.Duration> at = default)
        => Keyframed ? cycle.At(at.IfNone(Now)) : (at | time).Bind(now => Progressed(key, cycle, now, at.IsNone));

    private Option<Fraction> Progressed(Key key, MotionCycle cycle, NodaTime.Duration now, bool followClock) {
        RunningCycle running = Previous<RunningCycle>(key)
            .Filter(held => held.Cycle == cycle).IfNone(() => new RunningCycle(cycle, now));
        Option<Fraction> progress = cycle.At(now - running.Start);
        if (followClock)
            Keep(key, running, progress.IsSome);
        return progress;
    }

    private Option<T> Previous<T>(Key key) where T : class => prior.Find(key).Bind(static held => held is T channel ? Some(channel) : None);

    private void Keep(Key key, object channel, bool moving)
        => _drawn = (Channels.AddOrUpdate(key, channel), time.IsSome && moving ? _drawn.Moving.TryAdd(key) : _drawn.Moving.Remove(key));
}

public sealed record WidgetState<TState> where TState : notnull {
    private readonly Snapshot<TState> _snapshot;
    private readonly Func<Commit<TState>, IO<Unit>> _write;
    private readonly Func<Key, Key> _keyed;
    private readonly Atom<(bool State, PointerObservation Pointer)> _seen;

    private readonly WidgetHistory _history;
    private readonly FontCollection _fonts;

    private WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, Func<Key, Key> keyed,
        RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme, Option<Key> hovered, Option<SessionView> session,
        WidgetHistory history, FontCollection fonts, Atom<(bool State, PointerObservation Pointer)> seen)
        => (_snapshot, _write, _keyed, Document, Units, Theme, Hovered, Session, _history, _fonts, _seen)
            = (snapshot, write, keyed, document, units, theme, hovered, session, history, fonts, seen);

    internal WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme,
        Option<Key> hovered, Option<SessionView> session, WidgetHistory history, FontCollection fonts)
        : this(snapshot, write, identity, document, units, theme, hovered, session, history, fonts, Atom((State: false, Pointer: PointerObservation.None))) { }

    internal WidgetMotion Transitions { get; init; } = new(default);
    internal Widget Echo { get; init; } = Widget.Empty;
    private Option<Key> TransitionScope { get; init; }

    public Option<Key> Hovered { get; private init; }

    public Option<Key> Captured { get; internal init; }

    public Option<(Guid Viewport, Key Target)> Focus { get; internal init; }

    public Option<(Guid Viewport, Key Target)> Field { get; internal init; }

    internal Option<(Guid Viewport, Point2d Client)> Pointer { get; init; }

    public Option<Guid> PointerViewport
        => Observing(Pointer.Map(static point => point.Viewport), PointerObservation.Viewport);

    public Option<Point2d> PointerIn(Guid viewport)
        => Observing(Pointer.Filter(point => point.Viewport == viewport).Map(static point => point.Client), PointerObservation.Position);

    public bool Inspecting { get; internal init; }

    public Option<SessionView> Session { get; }

    public Seq<(object Value, UndoRecordEntry Record, StateEdit Press)> History(Bound bound) => _history.Read(Document, bound, Held);

    public Seq<(T Value, UndoRecordEntry Record, StateEdit Press)> History<T>(Bound<T> bound) where T : notnull
        => History((Bound)bound).Choose(static entry => entry.Value is T value ? Some((value, entry.Record, entry.Press)) : Option<(T, UndoRecordEntry, StateEdit)>.None);

    public TState Value => Observing(_snapshot.Targets[0]);

    public Seq<TState> Targets => Observing(_snapshot.Targets);

    public RhinoDoc Document { get; }

    public DocumentUnits Units { get; }

    public Option<SolvedTheme> Theme { get; }

    public WidgetPresence Presence { get; internal init; } = WidgetPresence.Shown;

    public FontCollection Fonts => Theme.Map(static theme => theme.Host.Fonts).IfNone(_fonts);

    internal WidgetState<TState> InViewport(Guid viewport, Option<Guid> hoveredIn)
        => this with {
            Pointer = Pointer.Filter(point => point.Viewport == viewport),
            Hovered = Hovered.Filter(_ => hoveredIn == Some(viewport)),
            Focus = Focus.Filter(focused => focused.Viewport == viewport),
            Field = Field.Filter(field => field.Viewport == viewport),
            TransitionScope = Some<Key>(new Key.Named(viewport.ToString())),
        };

    public double Width(string text, double size, Font.FontWeight weight)
        => Width(text, size, new WidgetStyle { Weight = weight });

    public double Width(string text, double size, WidgetStyle style) {
        CultureInfo culture = Theme.Map(static theme => theme.Host.Format.Culture).IfNone(LocalText.Culture);
        return Fonts.Layout([text], style.Typeface(WidgetStyle.DefaultFace(Theme)) with { Size = (float)size }, culture).Size.Width;
    }

    // --- [TRANSITIONS]

    private Key TransitionKey(Key key) {
        Key property = _keyed(key);
        return TransitionScope.Map(property.Under).IfNone(property);
    }

    public T Sampled<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at = default, bool fades = false) where T : notnull, IInterpolated<T>
        => Sample(key, target, curve, at, fades: fades).Value;

    public MotionSample<T> Sample<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at = default, Func<T, bool>? accepts = null, bool fades = false)
        where T : notnull, IInterpolated<T>
        => Transitions.Sample(TransitionKey(key), target, Theme.Map(theme => theme.Motion.Map(
            full: curve,
            less: (fades, curve) switch {
                (false, _) => TimingCurve.Instant,
                (true, TimingCurve.Spring or TimingCurve.Decay) => theme.Timing.Fade,
                (true, _) => curve,
            },
            none: TimingCurve.Instant)).IfNone(curve), at, accepts);

    public MotionSample<T> Sample<T>(Key key, Animation<T> track, NodaTime.Duration at) where T : notnull, IInterpolated<T>
        => WidgetMotion.Sample(TransitionKey(key), track, at);

    public Option<T> Destination<T>(Key key) where T : notnull, IInterpolated<T> => Transitions.Destination<T>(TransitionKey(key));

    public Option<Fraction> Sampled(Key key, MotionCycle cycle, Option<NodaTime.Duration> at = default)
        => Transitions.Keyframed || Theme.ForAll(static theme => theme.Motion == MotionLevel.Full)
            ? Transitions.Sample(TransitionKey(key), cycle, at)
            : None;

    // --- [OBSERVATION]

    public bool Held => Observing(_snapshot.Held.IsSome);

    public Option<Error> Refused => Observing(toSeq(_snapshot.Refused.Values).Head);

    internal bool Observed => _seen.Value.State;

    internal PointerObservation PointerObserved => _seen.Value.Pointer;

    public bool Holds(Property<TState> property) => Observing(_snapshot.Held.Exists(held => held.Within(_keyed(property.Key))));

    public bool Active(Property<TState> property) => Held ? Holds(property) : Hovered.Exists(key => key.Within(_keyed(property.Key)));

    internal Readout Reached<T>(Property<TState, T> property) where T : notnull
        => _snapshot.Targets.Choose(property.Read).Strict() switch {
            { Count: > 1 } values => values.Count(value => EqualityComparer<T>.Default.Equals(value, values[0])) switch {
                var alike when alike == values.Count => LocalText.Of("  all {0}", alike).Local,
                var alike => LocalText.Of("  {0} of {1} reach it", alike, values.Count).Local,
            },
            _ => new Readout(),
        };

    private T Observing<T>(T value, PointerObservation pointer = PointerObservation.None)
        => ignore(_seen.Swap(held => (held.State || pointer is PointerObservation.None, held.Pointer < pointer ? pointer : held.Pointer))).Return(value);

    // --- [PROPERTIES]

    public Bound<T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => Of(Property.Of(member));

    private double ModelScale => LengthUnit.Scale(in LengthUnit.Meters, Units.Length);

    public Bound<T> Of<T>(Property<TState, T> property) where T : notnull
        => (property with { Key = _keyed(property.Key) }).In(_snapshot, primary: true).Rescaled(ModelScale);

    public Bound<T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member) where TInner : notnull where T : notnull => Of(Property.Of(outer, member));

    public Seq<Bound> Derived
        => Property.Derived<TState>().Map(property => (property with { Key = _keyed(property.Key) }).In(_snapshot, primary: true).Rescaled(ModelScale));

    // --- [EDITS]

    public StateEdit Press(string name, Func<TState, Fin<TState>> change) => new((_, _) => _write(new Commit<TState>(name, change)));

    public StateEdit Press<T>(Property<TState, T> property, Func<T, T> change) where T : notnull {
        Bound<T> bound = (property with { Key = _keyed(property.Key) }).In(_snapshot, primary: true);
        return new((_, _) => bound.Value.Map(shown => bound.Edited(new Edit<T>(EditPhase.Commit, current => change(bound.Mixed ? shown : current)) { Value = shown }))
            .IfNone(unitIO));
    }

    public StateEdit Run(string name, Func<TState, IO<TState>> work) => new((_, _) => Worked(name, work));

    public StateEdit Dropped(string name, Func<TState, Seq<ObjRef>, Point3d, IO<TState>> work) => new((on, at) => Worked(name, state => work(state, on, at)));

    private IO<Unit> Worked(string name, Func<TState, IO<TState>> work)
        => from targets in IO.lift(() => _snapshot.Targets)
           from moved in targets.Traverse(work).As()
           let changes = targets.Zip(moved).ToLookup(static pair => pair.First, static pair => pair.Second)
           from unique in IO.lift(Fault.Unless(changes.All(static results => !results.Distinct().Skip(1).Any()), RhinoReason.Repeated, name))
           from committed in _write(new Commit<TState>(name, state => toSeq(changes[state]).Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))))
           select committed;

    // --- [SCOPES]

    public Seq<WidgetState<TItem>> Each<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write) where TItem : notnull
        => read(Value).Map((_, index) => Item(read, write, new Key.Ordinal((uint)index), items => items.At(index).Map(_ => index), static _ => true));

    public Seq<WidgetState<TItem>> Each<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write, Func<TItem, Key> identity) where TItem : notnull
        => toSeq(read(Value).AsEnumerable().GroupBy(identity).Where(static group => !group.Skip(1).Any()).Select(static group => group.Key))
            .Map(key => Item(read, write, key, items => items.AsEnumerable().Select((item, index) => (item, index))
                .Where(row => identity(row.item) == key).Take(2).ToArray() is [var current] ? Some(current.index) : None,
                item => identity(item) == key)).Strict();

    private WidgetState<TItem> Item<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write,
        Key key, Func<Seq<TItem>, Option<int>> locate, Func<TItem, bool> accepts) where TItem : notnull {
        return Focused(state => At(read(state)), (state, item) => Replaced(state, read(state), item), Some(key));

        Option<TItem> At(Seq<TItem> items) => locate(items).Bind(index => items.At(index));

        Fin<TState> Replaced(TState state, Seq<TItem> items, TItem item)
            => from index in locate(items).ToFin(Fault.Of(RhinoReason.Missing, key))
               from accepted in Fault.Unless(accepts(item), RhinoReason.Mismatched, key)
               from updated in write(state, items.Take(index) + item.Cons(items.Skip(index + 1)))
               select updated;
    }

    public WidgetState<TInner> Under<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write) where TInner : notnull
        => Focused(read, write, None);

    public Option<WidgetState<TInner>> Under<TInner>(Key key, Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write) where TInner : notnull
        => Observing(_snapshot.Targets.Head.Bind(read)).Map(_ => Focused(read, write, Some(key)));

    private WidgetState<TInner> Focused<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write, Option<Key> prefix) where TInner : notnull
        => new(
            _snapshot.In(read, write),
            commit => _write(new Commit<TState>(commit.Name, outer =>
                read(outer).ToFin(Fault.Of(RhinoReason.Missing, typeof(TInner))).Bind(commit.Change).Bind(next => write(outer, next)))),
            key => _keyed(prefix.Map(key.Under).IfNone(key)),
            Document, Units, Theme, Hovered, Session, _history, _fonts, _seen) {
            Inspecting = Inspecting, Pointer = Pointer, Captured = Captured, Focus = Focus, Field = Field,
            Presence = Presence, Transitions = Transitions, TransitionScope = TransitionScope,
        };
}

public sealed record WidgetRequest<TState>(WidgetDefinition<TState> Definition, StateSource<TState> Source) : Request<TState> where TState : notnull {
    public WidgetRequest(WidgetDefinition<TState> definition, TState initial) : this(definition, StateSource.Held(initial)) { }

    public Option<Property<TState>> Holding { get; init; }
    public Option<ViewportTarget> Viewport { get; init; }

    private IO<TState> Now => Source.Read.Bind(static states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))));

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TState, IO<T>> answered)
        => (from store in use(Editing.Store.Open(Source, RhinoQuantities.Of(doc))).OnMainThread
            from shown in Definition.Show(
                new WidgetSource<TState>.State(Source, new WidgetHost.Overlay { Document = Some(doc) }) { Held = Holding.Map(static value => value.Key) }, store)
            from answer in Holding.Match(Some: value => Held(doc, prompt, answered, value, shown, store), None: () => Asking(doc, prompt, answered, shown))
            select answer).Bracket();

    // --- [HOLDING]

    private IO<T> Held<T>(RhinoDoc doc, Prompt<T> prompt, Func<TState, IO<T>> answered, Property<TState> value, ShownWidget shown, Store<TState> store)
        => from view in Viewports.With(doc, Viewport.IfNone(static () => new ViewportTarget.Active()), static active => IO.pure(Some(active.Viewport.Id)))
               | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<Guid>.None))
           from widget in shown.Defined
           from state in store.Now
           let holds = widget.Parts.Choose(part => part.Input is PartInput.Hold hold
               ? hold.Held.Filter(bound => bound.Key == value.Key).Map(bound => (Part: part, Bound: bound, hold.Drag)) : None)
           let target = (holds.Find(row => row.Part.Viewport == view) || holds.Find(static row => row.Part.Viewport.IsNone))
               .IfNone(() => (new WidgetPart(), value.In(state, primary: true), new Drag()))
           from owner in IO.lift(static () => new object())
           let scope = shown.Edits.Map(edits => edits.Scoped(ScalarScope.Still, owner)).IfNone(ScalarScope.Still)
           let feedback = shown.Edits.Bind(edits => edits.Feedback(owner))
           let anchor = target.Part.Anchor(scope)
           let release = shown.Edits.Map(edits => edits.Release(owner).Map(unit)).IfNone(unitIO)
           let accept = new Func<IO<Unit>, IO<Option<T>>>(edit => edit >> store.Now.Bind(next =>
               next.Refused.Find(value.Key).Match(Some: IO.fail<Option<T>>, None: static () => IO.pure(Option<T>.None))))
           let begin = shown.Edits.Map(edits => edits.Started([target.Part], owner)).IfNone(unitIO) >> shown.Together(target.Part.Moved(scope, anchor, EditPhase.Begin))
           let routes = prompt.Bind(static result => IO.pure(Some(result)))
           let accepted = routes.Accepts.Values.Exists(static value => value.Result is GetResult.Number) ? routes.Accepts.Values
               : routes.Accepts.Values + target.Bound.Read(new Typing<Option<T>>(target.Bound,
                   number => accept(shown.Together(target.Drag.Entered(scope, target.Bound, number, feedback)))))
           let scoped = routes with { Accepts = routes.Accepts with { Values = accepted } }
           from run in target.Part.Held(doc, scope, PickMoment.Press, shown.Together, feedback: feedback)
               .Bind(held => IO.lift(held.ToFin(Fault.Of(RhinoReason.Missing, value.Key))))
               .Map(held => held.Request.Ask(doc, scoped, pick => accept(held.Commit(pick))))
               | @catch(error => error.Only(RhinoReason.Invalid, RhinoReason.Unavailable, RhinoReason.Unsupported, RhinoReason.Declined, RhinoReason.Missing)
                   && accepted.Exists(static input => input.Result is GetResult.Number), _ =>
                       IO.pure(scoped.Run(doc, static () => new GetNumber(), static (getter, _) => IO.lift(getter.Get), static _ => [])))
           from routed in Holds.While(doc, begin >> run).Ensuring(outcome => outcome is Fin<Option<T>>.Succ({ IsNone: true })
               ? unitIO : shown.Together(target.Part.Moved(scope, anchor, EditPhase.Cancel))).Ensuring(release)
           from answer in routed.Match(Some: IO.pure, None: () => prompt.Answer(Now.Bind(answered)))
           select answer;

    private sealed record Typing<T>(Bound Value, Func<double, IO<T>> Accept) : IShapeReader<Seq<AcceptedValue<T>>> {
        public Seq<AcceptedValue<T>> Read<TValue>() where TValue : notnull
            => Value is Bound<TValue> { Settable: true } typed && typed.InBaseCoordinates() is { Domain: Domain<TValue>.Measured domain } basis
                && BoundComponents.For(typed).ToOption().Exists(static codec => codec.Count is 1)
                ? [AcceptedValue.Of(domain, value => IO.lift(() => typed.FromBaseCoordinates(value).Bind(number =>
                    Domain.Number(number).ToFin(Fault.Of(RhinoReason.Unsupported, Value.Key)))).Bind(Accept), basis.Value)]
                : [];
    }

    // --- [ASKING]

    private IO<T> Asking<T>(RhinoDoc doc, Prompt<T> prompt, Func<TState, IO<T>> answered, ShownWidget shown)
        => Monad.recur(unit, _ => Awaiting(doc, prompt, answered, shown)).As();

    private IO<Next<Unit, T>> Awaiting<T>(RhinoDoc doc, Prompt<T> prompt, Func<TState, IO<T>> answered, ShownWidget shown) {
        Prompt<IO<Next<Unit, T>>> routes = prompt.Bind(static result => IO.pure(IO.pure(Next.Done<Unit, T>(result))));
        return new WindowRequest(WindowShape.Point) { Point = new PointRequest { On = PickMoment.Release } }.Ask(doc, routes with {
            Accepts = routes.Accepts with { Nothing = new NothingEntry<IO<Next<Unit, T>>>(None, IO.pure(prompt.Answer(Now.Bind(answered)).Map(Next.Done<Unit, T>))) },
        }, pick => IO.pure(Pressed(doc, shown, pick).Map(static _ => Next.Loop<Unit, T>(unit)))).Bind(identity);
    }

    private static IO<Unit> Pressed(RhinoDoc doc, ShownWidget shown, WindowPick pick)
        => pick.At.Match(Left: window => pick.View.Map(frame => Viewports.With(doc, frame.Viewport, active => {
            System.Drawing.Rectangle port = active.Viewport.Bounds;
            Point2d local = Viewports.ToLocal(port, new Point2d(window.X, window.Y));
            return when(port.Contains(window), shown.Pressed(doc, active.Viewport, new System.Drawing.Point((int)local.X, (int)local.Y))).As();
        })).IfNone(unitIO),
            Right: static _ => unitIO);
}
