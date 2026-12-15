using Rasm.Traversals;

namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StateSource<T>(IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        Atom<Seq<Commit<T>>> draft = Atom(Seq<Commit<T>>());
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        IO<Seq<T>> read =
            from targets in source.Read
            from held in draft.ValueIO
            select held.Fold(targets, static (shown, commit) => shown.Traverse(commit.Change).As().IfFail(shown));
        return new(
            read,
            Source.merge(source.Changed, drafted.Source, new Source<Unit>(applied.runSource.Bind(flag =>
                from held in draft.ValueIO
                from _ in draft.SwapIO(now => now.Skip(held.Count))
                from __ in when(flag, held.MapM(source.Write).Map(static _ => unit)).As()
                select unit))),
            commit =>
                from shown in read
                from _ in IO.lift(() => shown.Traverse(commit.Change).As())
                from __ in draft.SwapIO(held => held.Add(commit))
                from ___ in drafted.Post(unit)
                select unit);
    }

    // --- [JOINS]

    public static StateSource<TState> Join<T1, T2, TState>(StateSource<T1> first, StateSource<T2> second, Func<T1, T2, TState> join, Func<TState, (T1, T2)> split)
        where T1 : notnull where T2 : notnull where TState : notnull
        => new(
            from ones in first.Read
            from twos in second.Read
            select ones.Bind(one => twos.Map(two => join(one, two))),
            Source.merge(first.Changed, second.Changed),
            commit =>
                from ones in first.Read
                from twos in second.Read
                from _ in Written(first, commit.Name, ones, one => twos.Head.Map(two => commit.Change(join(one, two)).Map(state => split(state).Item1)).IfNone(() => one))
                from __ in Written(second, commit.Name, twos, two => ones.Head.Map(one => commit.Change(join(one, two)).Map(state => split(state).Item2)).IfNone(() => two))
                select unit);

    public static StateSource<TState> Join<T1, T2, T3, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, Func<T1, T2, T3, TState> join, Func<TState, (T1, T2, T3)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where TState : notnull
        => Join(
            Join(first, second, static (one, two) => (one, two), static pair => pair), third,
            (pair, three) => join(pair.Item1, pair.Item2, three),
            state => {
                (T1 one, T2 two, T3 three) = split(state);
                return ((one, two), three);
            });

    public static StateSource<TState> Join<T1, T2, T3, T4, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, Func<T1, T2, T3, T4, TState> join, Func<TState, (T1, T2, T3, T4)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where TState : notnull
        => Join(
            Join(first, second, third, static (one, two, three) => (one, two, three), static triple => triple), fourth,
            (triple, four) => join(triple.Item1, triple.Item2, triple.Item3, four),
            state => {
                (T1 one, T2 two, T3 three, T4 four) = split(state);
                return ((one, two, three), four);
            });

    public static StateSource<TState> Join<T1, T2, T3, T4, T5, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, StateSource<T5> fifth,
        Func<T1, T2, T3, T4, T5, TState> join, Func<TState, (T1, T2, T3, T4, T5)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where T5 : notnull where TState : notnull
        => Join(
            Join(first, second, third, fourth, static (one, two, three, four) => (one, two, three, four), static quad => quad), fifth,
            (quad, five) => join(quad.Item1, quad.Item2, quad.Item3, quad.Item4, five),
            state => {
                (T1 one, T2 two, T3 three, T4 four, T5 five) = split(state);
                return ((one, two, three, four), five);
            });

    public static StateSource<TState> Join<T1, T2, T3, T4, T5, T6, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, StateSource<T4> fourth, StateSource<T5> fifth, StateSource<T6> sixth,
        Func<T1, T2, T3, T4, T5, T6, TState> join, Func<TState, (T1, T2, T3, T4, T5, T6)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where T4 : notnull where T5 : notnull where T6 : notnull where TState : notnull
        => Join(
            Join(first, second, third, fourth, fifth, static (one, two, three, four, five) => (one, two, three, four, five), static quint => quint), sixth,
            (quint, six) => join(quint.Item1, quint.Item2, quint.Item3, quint.Item4, quint.Item5, six),
            state => {
                (T1 one, T2 two, T3 three, T4 four, T5 five, T6 six) = split(state);
                return ((one, two, three, four, five), six);
            });

    private static IO<Unit> Written<T>(StateSource<T> part, string name, Seq<T> held, Func<T, Fin<T>> change) where T : notnull
        => IO.lift(() => held.Traverse(change).As()).Bind(next => when(next != held, part.Write(new Commit<T>(name, change))).As());
}
