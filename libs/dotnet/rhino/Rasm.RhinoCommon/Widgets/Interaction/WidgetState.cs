using Rasm.RhinoCommon.Widgets.Drawing;
using System.Globalization;
using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PointerObservation { None, Viewport, Position }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StateEdit(Func<Seq<ObjRef>, Point3d, IO<Unit>> Ran);

internal sealed class WidgetHistory {
    private sealed record Timeline(HashMap<Key, object> Current, HashMap<uint, HashMap<Key, object>> Before, Seq<UndoRecordEntry> Undoable);

    private readonly Atom<Timeline> _timeline = Atom(new Timeline(default, default, default));

    internal IO<Unit> Watch(RhinoDoc document) {
        IO<Unit> recorded = UndoRecords.Read(document).Bind(records => Change(held => held with { Undoable = records.Undoable }));
        return recorded >> DocumentEvents.UndoRedone.In(document).Within(change => change switch {
            _ when change.IsEndRecording || change.IsEndUndo || change.IsEndRedo => recorded,
            { IsBeginRecording: true } => Change(held => held with { Before = held.Before.AddOrUpdate(change.UndoSerialNumber, held.Current) }),
            { IsPurgeRecord: true } => Change(held => held with { Before = held.Before.Remove(change.UndoSerialNumber) }) >> recorded,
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

    private readonly Snapshot<TState> _snapshot;
    private readonly Func<Commit<TState>, IO<Unit>> _write;
    private readonly Func<Key, Key> _keyed;
    private readonly Atom<(bool State, PointerObservation Pointer)> _seen;

    private readonly WidgetHistory _history;
    private readonly Shaping _shaping;
    private static readonly TimingCurve s_instant = new TimingCurve.Instant();

    private WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, Func<Key, Key> keyed,
        RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme, Option<Key> hovered, Option<SessionView> session,
        WidgetHistory history, Shaping shaping, Atom<(bool State, PointerObservation Pointer)> seen)
        => (_snapshot, _write, _keyed, Document, Units, Theme, Hovered, Session, _history, _shaping, _seen)
            = (snapshot, write, keyed, document, units, theme, hovered, session, history, shaping, seen);

    internal WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme,
        Option<Key> hovered, Option<SessionView> session, WidgetHistory history, Shaping shaping)
        : this(snapshot, write, identity, document, units, theme, hovered, session, history, shaping, Atom((State: false, Pointer: PointerObservation.None))) { }

    internal WidgetMotion Transitions { get; init; } = new(default);

    public Option<Key> Hovered { get; }

    public Option<Key> Captured { get; internal init; }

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

    public Shaping Shaping => Theme.Map(static theme => theme.Host.Shaping).IfNone(_shaping);

    public T Sampled<T>(Key key, T target, TimingCurve curve) where T : notnull, IInterpolated<T>
        => Sampled(key, target, curve, None);

    public T Sampled<T>(Key key, T target, NodaTime.Duration now, TimingCurve curve) where T : notnull, IInterpolated<T>
        => Sampled(key, target, curve, Some(now));

    private T Sampled<T>(Key key, T target, TimingCurve curve, Option<NodaTime.Duration> at) where T : notnull, IInterpolated<T>
        => Transitions.Sample(_keyed(key), target, Theme.Exists(static theme => theme.Motion != MotionLevel.Full) ? s_instant : curve, at);

    public Option<T> Destination<T>(Key key) where T : notnull, IInterpolated<T> => Transitions.Destination<T>(_keyed(key));

    public Option<Fraction> Sampled(Key key, MotionCycle cycle) => Sampled(key, cycle, None);

    public Option<Fraction> Sampled(Key key, MotionCycle cycle, NodaTime.Duration now)
        => Sampled(key, cycle, Some(now));

    private Option<Fraction> Sampled(Key key, MotionCycle cycle, Option<NodaTime.Duration> at)
        => Transitions.Keyframed || Theme.Exists(static theme => theme.Motion == MotionLevel.Full)
            ? Transitions.Sample(_keyed(key), cycle, at)
            : None;

    public double Width(string text, double size, Font.FontWeight weight)
        => Width(text, size, new WidgetStyle { Weight = weight });

    public double Width(string text, double size, WidgetStyle style) {
        CultureInfo culture = Theme.Map(static theme => theme.Host.Format.Culture).IfNone(LocalText.Culture);
        return Shaping.Width(style.Uppercase.IfNone(noneValue: false) ? text.ToUpper(culture) : text, style.Typeface(WidgetStyle.DefaultFace(Theme)), (float)size, culture);
    }

    public bool Held => Observing(_snapshot.Held.IsSome);

    public Option<Error> Refused => Observing(toSeq(_snapshot.Refused.Values).Head);

    internal bool Observed => _seen.Value.State;

    internal PointerObservation PointerObserved => _seen.Value.Pointer;

    public bool Holds(Property<TState> property) => Observing(_snapshot.Held.Exists(held => held.Within(_keyed(property.Key))));

    public bool Active(Property<TState> property) => Held ? Holds(property) : Hovered.Exists(key => key.Within(_keyed(property.Key)));

    internal Readout Reached<T>(Property<TState, T> property) where T : notnull
        => _snapshot.Targets.Choose(property.Read).Strict() switch {
            { Count: > 1 } values => values.Count(value => System.Collections.Generic.EqualityComparer<T>.Default.Equals(value, values[0])) switch {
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
        return new((_, _) => bound.Value.Map(value => bound.Write(EditPhase.Commit, change(value))).IfNone(unitIO));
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

    // --- [COMPOSITION]

    public Seq<WidgetState<TItem>> Each<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write) where TItem : notnull
        => read(Value).Map((_, index) => Focused(state => read(state).At(index),
            (TState state, TItem item) => write(state, read(state).Map((held, at) => at == index ? item : held).Strict()),
            Some<Key>(new Key.Ordinal((uint)index))));

    public WidgetState<TInner> Under<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write) where TInner : notnull
        => Focused(read, write, None);

    private WidgetState<TInner> Focused<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write, Option<Key> prefix) where TInner : notnull
        => new(
            new Snapshot<TInner>(_snapshot.Targets.Choose(read), (property, edit) => _snapshot.Edited(property.Under(read, write), edit.In(read, write))) {
                Default = _snapshot.Default.Bind(read), Held = _snapshot.Held, Locked = _snapshot.Locked, Format = _snapshot.Format, Refused = _snapshot.Refused,
            },
            commit => _write(new Commit<TState>(commit.Name, outer =>
                read(outer).ToFin(Fault.Of(RhinoReason.Missing, typeof(TInner))).Bind(commit.Change).Bind(next => write(outer, next)))),
            key => _keyed(prefix.Map(key.Under).IfNone(key)),
            Document, Units, Theme, Hovered, Session, _history, _shaping, _seen) {
            Inspecting = Inspecting, Pointer = Pointer, Captured = Captured, Transitions = Transitions,
        };
}
