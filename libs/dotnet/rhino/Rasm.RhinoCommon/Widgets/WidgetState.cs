using System.Globalization;
using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.Presentation.Typography;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PointerObservation { None, Viewport, Position }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StateEdit(Func<Seq<ObjRef>, Point3d, IO<Unit>> Ran);

internal sealed class WidgetHistory {
    private readonly Atom<HashMap<Key, object>> _current = Atom(HashMap<Key, object>());
    private readonly Atom<HashMap<uint, HashMap<Key, object>>> _before = Atom(HashMap<uint, HashMap<Key, object>>());
    private readonly Atom<Seq<UndoRecordEntry>> _undoable = Atom(Seq<UndoRecordEntry>());

    internal IO<Unit> Watch(RhinoDoc document) {
        IO<Unit> recorded = UndoRecords.Read(document).Bind(records => _undoable.SwapIO(_ => records.Undoable)).Map(static _ => unit);
        return recorded >> DocumentEvents.UndoRedone.In(document).Within(change => change switch {
            _ when change.IsEndRecording || change.IsEndUndo || change.IsEndRedo => recorded,
            { IsBeginRecording: true } => _before.SwapIO(rows => rows.AddOrUpdate(change.UndoSerialNumber, _current.Value)).Map(static _ => unit),
            { IsPurgeRecord: true } => _before.SwapIO(rows => rows.Remove(change.UndoSerialNumber)).Map(static _ => unit) >> recorded,
            _ => unitIO,
        });
    }

    internal Seq<(object Value, UndoRecordEntry Record, StateEdit Press)> Read(RhinoDoc document, Bound bound, bool held) {
        _ = held ? _current.Value : _current.Swap(values => bound.Read(new SnapshotOf(bound))
            .Map(value => values.AddOrUpdate(bound.Key, value)).IfNone(() => values.Remove(bound.Key)));
        HashMap<uint, HashMap<Key, object>> before = _before.Value;
        return _undoable.Value.Choose(record => before.Find(record.SerialNumber).Bind(values => values.Find(bound.Key))
            .Map(value => (value, record, new StateEdit((_, _) => UndoRecords.Undo(document, record.SerialNumber))))).Strict();
    }

    private sealed record SnapshotOf(Bound Bound) : IShapeReader<Option<object>> {
        public Option<object> Read<T>() where T : notnull => ((Bound<T>)Bound).Value.Map(static value => (object)value);
    }
}

internal sealed class WidgetMotion(HashMap<Key, object> prior, Option<NodaTime.Duration> time = default, bool keyframed = false) {
    private sealed record RunningCycle(MotionCycle Cycle, NodaTime.Duration Start);

    internal HashMap<Key, object> Channels { get; private set; }
    internal bool Moving { get; private set; }
    internal NodaTime.Duration Now => time.IfNone(NodaTime.Duration.Zero);
    internal bool Keyframed { get; } = keyframed;

    internal T Sample<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at = default) where T : notnull, IInterpolated<T>
        => Keyframed ? target : (at | time).Map(now => Retargeted(key, target, now, curve)).IfNone(target);

    internal Option<T> Destination<T>(Key key) where T : notnull, IInterpolated<T>
        => prior.Find(key).Bind(static held => Optional(held as Morph<T>)).Map(static held => held.To);

    private T Retargeted<T>(Key key, T target, NodaTime.Duration now, TimingCurve curve) where T : notnull, IInterpolated<T> {
        Morph<T> motion = curve is TimingCurve.Instant
            ? new(target, target, now, curve)
            : prior.Find(key).Bind(static held => Optional(held as Morph<T>))
                .Map(held => held.Retargeted(target, now, curve)).IfNone(() => new Morph<T>(target, target, now, curve));
        Channels = Channels.AddOrUpdate(key, motion);
        Moving |= time.IsSome && !motion.From.Equals(motion.To) && !motion.Settled(now);
        return motion.At(now);
    }

    internal Option<Fraction> Sample(Key key, MotionCycle cycle, Option<NodaTime.Duration> at = default)
        => Keyframed ? cycle.At(Now) : (at | time).Bind(now => Progressed(key, cycle, now));

    private Option<Fraction> Progressed(Key key, MotionCycle cycle, NodaTime.Duration now) {
        RunningCycle running = prior.Find(key).Bind(static held => Optional(held as RunningCycle))
            .Filter(held => held.Cycle == cycle).IfNone(() => new RunningCycle(cycle, now));
        Option<Fraction> progress = cycle.At(now - running.Start);
        Channels = Channels.AddOrUpdate(key, running);
        Moving |= time.IsSome && progress.IsSome;
        return progress;
    }
}

public sealed record WidgetState<TState> where TState : notnull {

    // --- [STATE]

    private readonly Scope _scope;
    private readonly Atom<(bool State, PointerObservation Pointer)> _seen;

    private readonly WidgetHistory _history;
    private readonly Shaping _shaping;
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();

    private WidgetState(Scope scope, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme, Option<Key> hovered,
        Option<SessionView> session, WidgetHistory history, Shaping shaping, Atom<(bool State, PointerObservation Pointer)> seen)
        => (_scope, Document, Units, Theme, Hovered, Session, _history, _shaping, _seen) = (scope, document, units, theme, hovered, session, history, shaping, seen);

    internal WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme,
        Option<Key> hovered, Option<SessionView> session, WidgetHistory history, Shaping shaping)
        : this(new Rooted(snapshot, write), document, units, theme, hovered, session, history, shaping, Atom((State: false, Pointer: PointerObservation.None))) { }

    internal WidgetMotion Transitions { get; init; } = new(default);

    public Option<Key> Hovered { get; }

    public Option<Key> Captured { get; internal init; }

    internal Option<(Guid Viewport, Point2d Client)> Pointer { get; init; }

    public Option<Guid> PointerViewport
        => ignore(_seen.Swap(static held => held.Pointer is PointerObservation.None ? (held.State, PointerObservation.Viewport) : held))
            .Return(Pointer.Map(static point => point.Viewport));

    public Option<Point2d> PointerIn(Guid viewport)
        => ignore(_seen.Swap(static held => (held.State, PointerObservation.Position)))
            .Return(Pointer.Filter(point => point.Viewport == viewport).Map(static point => point.Client));

    public bool Inspecting { get; internal init; }

    public Option<SessionView> Session { get; }

    public Seq<(object Value, UndoRecordEntry Record, StateEdit Press)> History(Bound bound) => _history.Read(Document, bound, Held);

    public Seq<(T Value, UndoRecordEntry Record, StateEdit Press)> History<T>(Bound<T> bound) where T : notnull
        => History((Bound)bound).Choose(static entry => entry.Value is T value ? Some((value, entry.Record, entry.Press)) : Option<(T, UndoRecordEntry, StateEdit)>.None);

    public TState Value => Observing(_scope.Targets[0]);

    public Seq<TState> Targets => Observing(_scope.Targets);

    public RhinoDoc Document { get; }

    public DocumentUnits Units { get; }

    public Option<SolvedTheme> Theme { get; }

    public Shaping Shaping => Theme.Map(static theme => theme.Host.Shaping).IfNone(_shaping);

    public T Sampled<T>(Key key, T target, TimingCurve curve) where T : notnull, IInterpolated<T>
        => Sampled(key, target, curve, None);

    public T Sampled<T>(Key key, T target, NodaTime.Duration now, TimingCurve curve) where T : notnull, IInterpolated<T>
        => Sampled(key, target, curve, Some(now));

    private T Sampled<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at) where T : notnull, IInterpolated<T>
        => Transitions.Sample(_scope.Keyed(key), target, Theme.Exists(static theme => theme.Motion != MotionLevel.Full) ? s_instant : curve, at);

    public Option<T> Destination<T>(Key key) where T : notnull, IInterpolated<T> => Transitions.Destination<T>(_scope.Keyed(key));

    public Option<Fraction> Sampled(Key key, MotionCycle cycle) => Sampled(key, cycle, None);

    public Option<Fraction> Sampled(Key key, MotionCycle cycle, NodaTime.Duration now)
        => Sampled(key, cycle, Some(now));

    private Option<Fraction> Sampled(Key key, MotionCycle cycle, Option<NodaTime.Duration> at)
        => Transitions.Keyframed || Theme.Exists(static theme => theme.Motion == MotionLevel.Full)
            ? Transitions.Sample(_scope.Keyed(key), cycle, at)
            : None;

    public double Width(string text, double size, Font.FontWeight weight)
        => Width(text, size, new WidgetStyle { Weight = weight });

    public double Width(string text, double size, WidgetStyle style) {
        CultureInfo culture = Theme.Map(static theme => theme.Host.Format.Culture).IfNone(LocalText.Culture);
        return Shaping.Width(style.Uppercase.IfNone(noneValue: false) ? text.ToUpper(culture) : text, style.Typeface(WidgetStyle.DefaultFace(Theme)), (float)size, culture);
    }

    public bool Held => Observing(_scope.Held.IsSome);

    public Option<Error> Refused => Observing(_scope.Refused);

    internal bool Observed => _seen.Value.State;

    internal PointerObservation PointerObserved => _seen.Value.Pointer;

    public bool Holds(Property<TState> property) => Observing(_scope.Held.Exists(held => held.Within(_scope.Keyed(property.Key))));

    public bool Active(Property<TState> property) => Held ? Holds(property) : Hovered.Exists(key => key.Within(_scope.Keyed(property.Key)));

    internal Readout Reached<T>(Property<TState, T> property) where T : notnull
        => _scope.Targets.Choose(property.Read).Strict() switch {
            { Count: > 1 } values => values.Count(value => System.Collections.Generic.EqualityComparer<T>.Default.Equals(value, values[0])) switch {
                var alike when alike == values.Count => LocalText.Of("  all {0}", alike).Local,
                var alike => LocalText.Of("  {0} of {1} reach it", alike, values.Count).Local,
            },
            _ => new Readout(),
        };

    private T Observing<T>(T value) => ignore(_seen.Swap(static held => (true, held.Pointer))).Return(value);

    // --- [PROPERTIES]

    public Bound<T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => Of(Property.Of(member));

    public Bound<T> Of<T>(Property<TState, T> property) where T : notnull => _scope.Of(property).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, Units.Length));

    public Bound<T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member) where TInner : notnull where T : notnull => Of(Property.Of(outer, member));

    public Seq<Bound> Derived => Property.Derived<TState>().Map(property => property.Open(new Bounding(this, property)));

    private sealed record Bounding(WidgetState<TState> State, Property<TState> Property) : IShapeReader<Bound> {
        public Bound Read<T>() where T : notnull => State.Of((Property<TState, T>)Property);
    }

    // --- [EDITS]

    public StateEdit Press(string name, Func<TState, Fin<TState>> change) => new((_, _) => _scope.Commit(name, change));

    public StateEdit Press<T>(Property<TState, T> property, Func<T, T> change) where T : notnull {
        Bound<T> bound = _scope.Of(property);
        return new((_, _) => bound.Value.Map(value => bound.Write(EditPhase.Commit, change(value))).IfNone(unitIO));
    }

    public StateEdit Run(string name, Func<TState, IO<TState>> work) => new((_, _) => Worked(name, work));

    public StateEdit Dropped(string name, Func<TState, Seq<ObjRef>, Point3d, IO<TState>> work) => new((on, at) => Worked(name, state => work(state, on, at)));

    private IO<Unit> Worked(string name, Func<TState, IO<TState>> work)
        => from targets in IO.lift(() => _scope.Targets)
           from moved in targets.Traverse(work).As()
           let changes = targets.Zip(moved).ToLookup(static pair => pair.First, static pair => pair.Second)
           from unique in IO.lift(Fault.Unless(changes.All(static results => !results.Distinct().Skip(1).Any()), RhinoReason.Repeated, name))
           from committed in _scope.Commit(name, state => toSeq(changes[state]).Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))
           select committed;

    // --- [COMPOSITION]

    public Seq<WidgetState<TItem>> Each<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write) where TItem : notnull
        => read(Value).Map((_, index) => new WidgetState<TItem>(
            new WidgetState<TItem>.Lifted<TState>(
                _scope,
                state => read(state).At(index),
                (state, item) => write(state, read(state).Map((held, at) => at == index ? item : held).Strict()),
                Some<Key>(new Key.Ordinal((uint)index))),
            Document, Units, Theme, Hovered, Session, _history, _shaping, _seen) {
            Inspecting = Inspecting, Pointer = Pointer, Captured = Captured, Transitions = Transitions,
        });

    public WidgetState<TInner> Under<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write) where TInner : notnull
        => new(new WidgetState<TInner>.Lifted<TState>(_scope, read, write, None), Document, Units, Theme, Hovered, Session, _history, _shaping, _seen) {
            Inspecting = Inspecting, Pointer = Pointer, Captured = Captured, Transitions = Transitions,
        };

    // --- [SCOPES]

    private abstract record Scope {
        public abstract Seq<TState> Targets { get; }

        public abstract Option<Key> Held { get; }

        public abstract Option<Error> Refused { get; }

        public abstract Bound<T> Of<T>(Property<TState, T> property) where T : notnull;

        public abstract Key Keyed(Key key);

        public abstract IO<Unit> Commit(string name, Func<TState, Fin<TState>> change);
    }

    private sealed record Rooted(Snapshot<TState> Snapshot, Func<Commit<TState>, IO<Unit>> Write) : Scope {
        public override Seq<TState> Targets => Snapshot.Targets;

        public override Option<Key> Held => Snapshot.Held;

        public override Option<Error> Refused => toSeq(Snapshot.Refused.Values).Head;

        public override Bound<T> Of<T>(Property<TState, T> property) => property.In(Snapshot) with { Value = Snapshot.Targets.Head.Bind(property.Read) };

        public override Key Keyed(Key key) => key;

        public override IO<Unit> Commit(string name, Func<TState, Fin<TState>> change) => Write(new Commit<TState>(name, change));
    }

    private sealed record Lifted<TOuter>(WidgetState<TOuter>.Scope Outer, Func<TOuter, Option<TState>> Read, Func<TOuter, TState, Fin<TOuter>> Write, Option<Key> Prefix) : Scope
        where TOuter : notnull {
        public override Seq<TState> Targets => Outer.Targets.Choose(Read);

        public override Option<Key> Held => Outer.Held;

        public override Option<Error> Refused => Outer.Refused;

        public override Bound<T> Of<T>(Property<TState, T> property) => Outer.Of(property.Under(Read, Write) with { Key = Prefix.Map(property.Key.Under).IfNone(property.Key) });

        public override Key Keyed(Key key) => Outer.Keyed(Prefix.Map(key.Under).IfNone(key));

        public override IO<Unit> Commit(string name, Func<TState, Fin<TState>> change)
            => Outer.Commit(name, outer => Read(outer).ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(change).Bind(next => Write(outer, next)));
    }
}
