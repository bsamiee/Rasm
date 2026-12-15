using System.Collections.Concurrent;
using System.Linq.Expressions;
using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StateEdit(Func<Option<ObjRef>, Point3d, IO<Unit>> Ran);

public sealed record WidgetState<TState> where TState : notnull {

    // --- [STATE]

    private static readonly ConcurrentDictionary<Type, Func<WidgetState<TState>, Property<TState>, Bound>> s_bounded = [];

    private readonly Scope _scope;
    private readonly Atom<bool> _seen;

    private WidgetState(Scope scope, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme, Atom<bool> seen)
        => (_scope, Document, Units, Theme, _seen) = (scope, document, units, theme, seen);

    internal WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, HashSet<Key> locked, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme)
        : this(new Rooted(snapshot, write, locked), document, units, theme, Atom(false)) { }

    public TState Value => Observing(_scope.Targets[0]);

    public RhinoDoc Document { get; }

    public DocumentUnits Units { get; }

    public Option<SolvedTheme> Theme { get; }

    public Option<Shaping> Shaping => Theme.Map(static theme => theme.Host.Shaping);

    public bool Held => Observing(_scope.Held);

    public Option<Error> Refused => Observing(_scope.Refused);

    internal bool Observed => _seen.Value;

    private T Observing<T>(T value) => ignore(_seen.Swap(static _ => true)).Return(value);

    // --- [PROPERTIES]

    public Bound<T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => Of(Property.Of(member));

    public Bound<T> Of<T>(Property<TState, T> property) where T : notnull => _scope.Of(property);

    public Bound<T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member) where TInner : notnull where T : notnull
        => Of(Property.Of(outer, member));

    public Seq<Bound> Derived
        => Property.Derived<TState>().Map(property => s_bounded.GetOrAdd(property.GetType(), static type => typeof(WidgetState<TState>)
            .GetMethod(nameof(Bounded), BindingFlags.NonPublic | BindingFlags.Static)!
            .MakeGenericMethod(type.GetGenericArguments()[1])
            .CreateDelegate<Func<WidgetState<TState>, Property<TState>, Bound>>())(this, property));

    private static Bound Bounded<T>(WidgetState<TState> state, Property<TState> property) where T : notnull => state.Of((Property<TState, T>)property);

    // --- [EDITS]

    public StateEdit Press(Func<TState, Fin<TState>> change) => new((_, _) => _scope.Commit(change));

    public StateEdit Run(Func<TState, IO<TState>> work) => new((_, _) => Worked(work));

    public StateEdit Dropped(Func<TState, Seq<ObjRef>, Point3d, IO<TState>> work) => new((on, at) => Worked(state => work(state, on.ToSeq(), at)));

    private IO<Unit> Worked(Func<TState, IO<TState>> work)
        => from targets in IO.lift(() => _scope.Targets)
           from moved in targets.Traverse(work).As()
           from committed in _scope.Commit(state => targets.Zip(moved).Find(pair => pair.First.Equals(state)).Map(static pair => pair.Second).ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))
           select committed;

    // --- [COMPOSITION]

    public Seq<WidgetState<TItem>> Each<TItem>(Func<TState, Seq<TItem>> read, Func<TState, Seq<TItem>, Fin<TState>> write) where TItem : notnull
        => read(Value).Map((_, index) => new WidgetState<TItem>(
            new WidgetState<TItem>.Lifted<TState>(
                _scope,
                state => read(state).At(index),
                (state, item) => write(state, read(state).Map((held, at) => at == index ? item : held).Strict()),
                Some<Key>(new Key.Ordinal((uint)index))),
            Document, Units, Theme, _seen));

    public WidgetState<TInner> Under<TInner>(Func<TState, Option<TInner>> read, Func<TState, TInner, Fin<TState>> write) where TInner : notnull
        => new(new WidgetState<TInner>.Lifted<TState>(_scope, read, write, None), Document, Units, Theme, _seen);

    // --- [SCOPES]

    private abstract record Scope {
        public abstract Seq<TState> Targets { get; }

        public abstract bool Held { get; }

        public abstract Option<Error> Refused { get; }

        public abstract Bound<T> Of<T>(Property<TState, T> property) where T : notnull;

        public abstract IO<Unit> Commit(Func<TState, Fin<TState>> change);
    }

    private sealed record Rooted(Snapshot<TState> Snapshot, Func<Commit<TState>, IO<Unit>> Write, HashSet<Key> Locked) : Scope {
        public override Seq<TState> Targets => Snapshot.Targets;

        public override bool Held => Snapshot.Held.IsSome;

        public override Option<Error> Refused => toSeq(Snapshot.Refused.Values).Head;

        public override Bound<T> Of<T>(Property<TState, T> property) => Locking(property.In(Snapshot), Locked.Contains(property.Key));

        private static Bound<T> Locking<T>(Bound<T> bound, bool locked) where T : notnull => bound with { Settable = bound.Settable && !locked };

        public override IO<Unit> Commit(Func<TState, Fin<TState>> change) => Write(new Commit<TState>(typeof(TState).Name, change));
    }

    private sealed record Lifted<TOuter>(WidgetState<TOuter>.Scope Outer, Func<TOuter, Option<TState>> Read, Func<TOuter, TState, Fin<TOuter>> Write, Option<Key> Prefix) : Scope
        where TOuter : notnull {
        public override Seq<TState> Targets => Outer.Targets.Choose(Read);

        public override bool Held => Outer.Held;

        public override Option<Error> Refused => Outer.Refused;

        public override Bound<T> Of<T>(Property<TState, T> property) => Outer.Of(Prefixed(property.Under(Read, Write)));

        private Property<TOuter, T> Prefixed<T>(Property<TOuter, T> lifted) where T : notnull => Prefix.Map(prefix => lifted with { Key = lifted.Key.Under(prefix) }).IfNone(lifted);

        public override IO<Unit> Commit(Func<TState, Fin<TState>> change)
            => Outer.Commit(outer => Read(outer).ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(change).Bind(next => Write(outer, next)));
    }
}
