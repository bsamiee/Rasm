using System.Globalization;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;

namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditPhase {
    public static readonly EditPhase Begin = new();
    public static readonly EditPhase Preview = new();
    public static readonly EditPhase Step = new();
    public static readonly EditPhase Commit = new();
    public static readonly EditPhase Cancel = new();
}

public sealed record Edit<T>(EditPhase Phase, Func<T, Fin<T>> Change) where T : notnull {
    public Option<T> Value { get; init; }

    public Fin<T> From(Option<T> current) => (current || Value).ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(Change);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => new(Phase, outer => From(read(outer)).Bind(next => write(outer, next)));
}

public sealed record Snapshot<T>(Seq<T> Targets, Func<Property<T>, Edit<T>, IO<Unit>> Edited) where T : notnull {
    public Option<T> Default { get; init; }
    public HashMap<Key, Error> Refused { get; init; }
    public Option<Key> Held { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);
}

public sealed record Commit<T>(string Name, Func<T, Fin<T>> Change) where T : notnull;

public sealed record StateSource<T>(IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull;

public sealed record StateReading<T>(IO<T> Read, Source<Unit> Changed) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Edit {
    public static Edit<T> To<T>(EditPhase phase, T value) where T : notnull => new(phase, _ => value) { Value = value };
}

public static class Store {
    public static IO<Store<T>> Open<T>(StateSource<T> source) where T : notnull => Store<T>.Opened(source);
}

public static class StateSource {

    // --- [SOURCES]

    public static StateSource<T> Held<T>(T initial) where T : notnull {
        Atom<(T Value, Option<Error> Refused)> held = Atom((Value: initial, Refused: Option<Error>.None));
        Conduit<Unit, Unit> changes = Conduit.make(Buffer<Unit>.Newest(1));
        return new(
            held.ValueIO.Map(static state => Seq(state.Value)),
            changes.Source,
            commit => held.SwapIO(state => commit.Change(state.Value).Map(next => (Value: next, Refused: Option<Error>.None)).IfFail(error => (state.Value, Some(error))))
                .Bind(state => state.Refused.Match(Some: IO.fail<Unit>, None: () => changes.Post(unit))));
    }

    public static StateSource<T> Deferred<T>(StateSource<T> source, Source<bool> applied) where T : notnull {
        Atom<(Seq<Commit<T>> Pending, Seq<Commit<T>> Taken)> draft = Atom((Pending: Seq<Commit<T>>(), Taken: Seq<Commit<T>>()));
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        IO<Seq<Commit<T>>> taken = draft.SwapIO(static held => (Pending: Seq<Commit<T>>(), Taken: held.Pending)).Map(static held => held.Taken);
        IO<Seq<T>> read =
            from targets in source.Read
            from held in draft.ValueIO
            select held.Pending.Fold(targets, static (shown, commit) => shown.Traverse(commit.Change).As().IfFail(shown));
        return new(
            read,
            Source.merge(source.Changed, drafted.Source, new Source<Unit>(applied.runSource.Bind(flag =>
                taken.Bind(held => when(flag, held.MapM(source.Write).Map(static _ => unit)).As())))),
            commit =>
                from shown in read
                from _ in IO.lift(() => shown.Traverse(commit.Change).As())
                from __ in draft.SwapIO(held => (held.Pending.Add(commit), held.Taken))
                from ___ in drafted.Post(unit)
                select unit);
    }

    // --- [JOINS]

    public static StateSource<TState> Join<T1, T2, TState>(StateSource<T1> first, StateSource<T2> second, Func<T1, T2, TState> combine, Func<TState, (T1, T2)> split)
        where T1 : notnull where T2 : notnull where TState : notnull
        => new(
            from ones in first.Read
            from twos in second.Read
            select ones.Bind(one => twos.Map(two => combine(one, two))),
            Source.merge(first.Changed, second.Changed),
            commit =>
                from ones in first.Read
                from twos in second.Read
                from _ in Written(first, commit.Name, ones, one => twos.Head.Map(two => commit.Change(combine(one, two)).Map(state => split(state).Item1)).IfNone(() => one))
                from __ in Written(second, commit.Name, twos, two => ones.Head.Map(one => commit.Change(combine(one, two)).Map(state => split(state).Item2)).IfNone(() => two))
                select unit);

    public static StateSource<TState> Join<T, TRead, TState>(StateSource<T> source, StateReading<TRead> reading, Func<T, TRead, TState> combine, Func<TState, T> split)
        where T : notnull where TRead : notnull where TState : notnull
        => new(
            from ones in source.Read
            from read in reading.Read
            select ones.Map(one => combine(one, read)),
            Source.merge(source.Changed, reading.Changed),
            commit =>
                from ones in source.Read
                from read in reading.Read
                from _ in Written(source, commit.Name, ones, one => commit.Change(combine(one, read)).Map(split))
                select unit);

    public static StateSource<TState> Join<T1, T2, T3, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, Func<T1, T2, T3, TState> combine, Func<TState, (T1, T2, T3)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where TState : notnull
        => Join(
            Join(first, second, static (one, two) => (one, two), static pair => pair), third,
            (pair, three) => combine(pair.Item1, pair.Item2, three),
            compose(split, static parts => ((parts.Item1, parts.Item2), parts.Item3)));

    public static StateSource<TState> Join<T1, T2, T3, T4, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, Func<T1, T2, T3, T4, TState> combine, Func<TState, (T1, T2, T3, T4)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where TState : notnull
        => Join(
            Join(first, second, third, static (one, two, three) => (one, two, three), static parts => parts), fourth,
            (parts, four) => combine(parts.Item1, parts.Item2, parts.Item3, four),
            compose(split, static parts => ((parts.Item1, parts.Item2, parts.Item3), parts.Item4)));

    public static StateSource<TState> Join<T1, T2, T3, T4, T5, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, StateSource<T5> fifth,
        Func<T1, T2, T3, T4, T5, TState> combine, Func<TState, (T1, T2, T3, T4, T5)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where T5 : notnull where TState : notnull
        => Join(
            Join(first, second, third, fourth, static (one, two, three, four) => (one, two, three, four), static parts => parts), fifth,
            (parts, five) => combine(parts.Item1, parts.Item2, parts.Item3, parts.Item4, five),
            compose(split, static parts => ((parts.Item1, parts.Item2, parts.Item3, parts.Item4), parts.Item5)));

    public static StateSource<TState> Join<T1, T2, T3, T4, T5, T6, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, StateSource<T5> fifth, StateSource<T6> sixth,
        Func<T1, T2, T3, T4, T5, T6, TState> combine, Func<TState, (T1, T2, T3, T4, T5, T6)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where T5 : notnull where T6 : notnull where TState : notnull
        => Join(
            Join(first, second, third, fourth, fifth, static (one, two, three, four, five) => (one, two, three, four, five), static parts => parts), sixth,
            (parts, six) => combine(parts.Item1, parts.Item2, parts.Item3, parts.Item4, parts.Item5, six),
            compose(split, static parts => ((parts.Item1, parts.Item2, parts.Item3, parts.Item4, parts.Item5), parts.Item6)));

    private static IO<Unit> Written<T>(StateSource<T> part, string name, Seq<T> held, Func<T, Fin<T>> change) where T : notnull
        => IO.lift(() => held.Traverse(change).As()).Bind(next => when(next != held, part.Write(new Commit<T>(name, change))).As());
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private static readonly Func<T, Fin<T>> s_kept = static value => value;

    private readonly StateSource<T> _source;
    private readonly Atom<Held> _held;
    private readonly Atom<Option<ForkIO<Unit>>> _following = Atom(Option<ForkIO<Unit>>.None);
    private readonly Conduit<Snapshot<T>, Snapshot<T>> _changes = Conduit.make(Buffer<Snapshot<T>>.Newest(1));

    private Store(StateSource<T> source, Seq<T> targets) => (_source, _held) = (source, Atom(new Held(targets)));

    public IO<Snapshot<T>> Now => _held.ValueIO.Map(Shown);

    public Source<Snapshot<T>> Changed => _changes.Source;

    // --- [LIFETIME]

    internal static IO<Store<T>> Opened(StateSource<T> source)
        => from targets in source.Read
           let store = new Store<T>(source, targets)
           from following in source.Changed.ReduceIO(unit, (_, _) => store.Followed.Map(static done => Reduced.Continue(done))).Fork()
           from _ in store._following.SwapIO(_ => Some(following))
           select store;

    public void Dispose()
        => ignore((
            from held in _held.SwapIO(Ended)
            from _ in held.Writes.MapM(Written)
            from following in _following.ValueIO
            from __ in following.Map(static fork => fork.Cancel).IfNone(unitIO)
            from ___ in _changes.Complete()
            select unit).RunSafe());

    // --- [EDITS]

    private IO<Unit> Edited(Property<T> property, Edit<T> edit)
        => from held in _held.SwapIO(held => Next(held, property.Key, property.Name, edit))
           from _ in held.Writes.MapM(Written)
           from __ in held.Writes switch {
               { IsEmpty: true } => _changes.Post(Shown(held)),
               _ => Followed,
           }
           select unit;

    private IO<Unit> Written((Key Key, Commit<T> Commit) write)
        => _source.Write(write.Commit).IfFail(error => _held.SwapIO(held => held with { Refused = held.Refused.AddOrUpdate(write.Key, error) }).Map(static _ => unit));

    private IO<Unit> Followed
        => from targets in _source.Read
           from held in _held.SwapIO(held => held with { Source = targets, Writes = [] })
           from _ in _changes.Post(Shown(held))
           select unit;

    private Snapshot<T> Shown(Held held)
        => new(held.Draft.Bind(draft => held.Source.Traverse(draft.Shown).As().ToOption()).IfNone(held.Source), Edited) {
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Key),
        };

    // --- [TRANSITIONS]

    private static Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(static draft => draft.Ending) };

    private static Held Next(Held held, Key key, string name, Edit<T> edit) {
        Held open = held.Draft.Filter(kept => kept.Key == key).Map(_ => held with { Writes = [] }).IfNone(() => Ended(held));
        Draft draft = open.Draft.IfNone(() => new Draft(key, name, s_kept, s_kept, Pending: false));
        Func<T, Fin<T>> next = value => draft.Steps(value).Bind(edit.Change);
        return edit.Phase.Switch(
            (Held: held, Open: open, Draft: draft, Next: next, Moved: open.Source.Traverse(next).As(), Cleared: open.Refused.Remove(key), Key: key, Name: name),
            begin: static state => Ended(state.Held) with {
                Draft = new Draft(state.Key, state.Name, s_kept, s_kept, Pending: false),
                Refused = state.Held.Refused.Remove(state.Key),
            },
            preview: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Shown = state.Next }, Refused = state.Cleared })
                .IfFail(_ => state.Open with { Draft = state.Draft }),
            step: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Steps = state.Next, Shown = state.Next, Pending = true }, Refused = state.Cleared })
                .IfFail(error => state.Open with { Draft = state.Draft, Refused = state.Open.Refused.AddOrUpdate(state.Key, error) }),
            commit: static state => state.Moved
                .Map(_ => state.Open with { Draft = None, Writes = state.Open.Writes.Add((state.Key, new Commit<T>(state.Name, state.Next))), Refused = state.Cleared })
                .IfFail(error => state.Open with {
                    Draft = None,
                    Writes = state.Open.Writes + state.Draft.Ending,
                    Refused = state.Open.Refused.AddOrUpdate(state.Key, error),
                }),
            cancel: static state => state.Open with { Draft = None, Refused = state.Cleared });
    }

    private sealed record Draft(Key Key, string Name, Func<T, Fin<T>> Steps, Func<T, Fin<T>> Shown, bool Pending) {
        internal Seq<(Key Key, Commit<T> Commit)> Ending
            => Pending switch {
                true => [(Key, new Commit<T>(Name, Steps))],
                false => [],
            };
    }

    private sealed record Held(Seq<T> Source) {
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(Key Key, Commit<T> Commit)> Writes { get; init; }
    }
}
