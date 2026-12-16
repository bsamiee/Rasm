using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StateEdit(Func<RhinoDoc, Option<ObjRef>, Point3d, IO<Unit>> Ran);

public sealed record WidgetState<TState> where TState : notnull {

    // --- [STATE]

    private readonly Scope _scope;
    private readonly Atom<bool> _seen;

    private WidgetState(Scope scope, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme, Atom<bool> seen)
        => (_scope, Document, Units, Theme, _seen) = (scope, document, units, theme, seen);

    internal WidgetState(Snapshot<TState> snapshot, Func<Commit<TState>, IO<Unit>> write, RhinoDoc document, DocumentUnits units, Option<SolvedTheme> theme)
        : this(new Rooted(snapshot, write), document, units, theme, Atom(value: false)) { }

    public TState Value => Observing(_scope.Targets[0]);

    public Seq<TState> Targets => Observing(_scope.Targets);

    public RhinoDoc Document { get; }

    public DocumentUnits Units { get; }

    public Option<SolvedTheme> Theme { get; }

    public Option<Shaping> Shaping => Theme.Map(static theme => theme.Host.Shaping);

    public bool Held => Observing(_scope.Held.IsSome);

    public Option<Error> Refused => Observing(_scope.Refused);

    internal bool Observed => _seen.Value;

    internal bool Holds(Property<TState> property) => Observing(_scope.Held.Exists(held => held.Within(property.Key)));

    internal Readout Reached<T>(Property<TState, T> property) where T : notnull
        => _scope.Targets.Filter(state => property.Read(state).IsSome).Map(state => property.Said(state, _scope.Format)).Strict() switch {
            { Count: > 1 } said => said.Count(text => string.Equals(text, said[0], StringComparison.Ordinal)) switch {
                var alike when alike == said.Count => $"  all {alike}",
                var alike => $"  {alike} of {said.Count} reach it",
            },
            _ => new Readout(),
        };

    private T Observing<T>(T value) => ignore(_seen.Swap(static _ => true)).Return(value);

    // --- [PROPERTIES]

    public Bound<T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => Of(Property.Of(member));

    public Bound<T> Of<T>(Property<TState, T> property) where T : notnull => _scope.Of(property).Rescaled(LengthUnit.Scale(in LengthUnit.Meters, Units.Length));

    public Bound<T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member) where TInner : notnull where T : notnull
        => Of(Property.Of(outer, member));

    public Seq<Bound> Derived => Property.Derived<TState>().Map(property => property.Open(new Bounding(this, property)));

    private sealed record Bounding(WidgetState<TState> State, Property<TState> Property) : IShapeReader<Bound> {
        public Bound Read<T>() where T : notnull => State.Of((Property<TState, T>)Property);
    }

    // --- [EDITS]

    public StateEdit Press(Func<TState, Fin<TState>> change) => new((_, _, _) => _scope.Commit(change));

    public StateEdit Press<T>(Property<TState, T> property, Func<T, T> change) where T : notnull => Pressed(_scope.Of(property), change);

    private static StateEdit Pressed<T>(Bound<T> bound, Func<T, T> change) where T : notnull
        => new((_, _, _) => bound.Value.Map(value => bound.Write(EditPhase.Commit, change(value))).IfNone(unitIO));

    public StateEdit Run(Func<TState, IO<TState>> work) => new((_, _, _) => Worked(work));

    public StateEdit Dropped(Func<TState, Seq<ObjRef>, Point3d, IO<TState>> work) => new((_, on, at) => Worked(state => work(state, on.ToSeq(), at)));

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

        public abstract Option<Key> Held { get; }

        public abstract QuantityFormat Format { get; }

        public abstract Option<Error> Refused { get; }

        public abstract Bound<T> Of<T>(Property<TState, T> property) where T : notnull;

        public abstract IO<Unit> Commit(Func<TState, Fin<TState>> change);
    }

    private sealed record Rooted(Snapshot<TState> Snapshot, Func<Commit<TState>, IO<Unit>> Write) : Scope {
        public override Seq<TState> Targets => Snapshot.Targets;

        public override Option<Key> Held => Snapshot.Held;

        public override QuantityFormat Format => Snapshot.Format;

        public override Option<Error> Refused => toSeq(Snapshot.Refused.Values).Head;

        public override Bound<T> Of<T>(Property<TState, T> property) => property.In(Snapshot) with { Value = Snapshot.Targets.Head.Bind(property.Read) };

        public override IO<Unit> Commit(Func<TState, Fin<TState>> change) => Write(new Commit<TState>(typeof(TState).Name, change));
    }

    private sealed record Lifted<TOuter>(WidgetState<TOuter>.Scope Outer, Func<TOuter, Option<TState>> Read, Func<TOuter, TState, Fin<TOuter>> Write, Option<Key> Prefix) : Scope
        where TOuter : notnull {
        public override Seq<TState> Targets => Outer.Targets.Choose(Read);

        public override Option<Key> Held => Outer.Held;

        public override QuantityFormat Format => Outer.Format;

        public override Option<Error> Refused => Outer.Refused;

        public override Bound<T> Of<T>(Property<TState, T> property) => Outer.Of(Prefixed(property.Under(Read, Write)));

        private Property<TOuter, T> Prefixed<T>(Property<TOuter, T> lifted) where T : notnull
            => Prefix.Map(prefix => lifted with { Key = lifted.Key.Under(prefix) }).IfNone(lifted);

        public override IO<Unit> Commit(Func<TState, Fin<TState>> change)
            => Outer.Commit(outer => Read(outer).ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(change).Bind(next => Write(outer, next)));
    }
}
