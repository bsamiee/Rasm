using System.Collections.Generic;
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
    public LanguageExt.HashSet<Key> Locked { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);
}

public sealed record Commit<T>(string Name, Func<T, Fin<T>> Change) where T : notnull;

public sealed record StateSource<T>(IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull {
    public Settlement Settlement { get; init; } = Settlement.Empty;
    public IO<LanguageExt.HashSet<Key>> Locked { get; init; } = IO.pure(LanguageExt.HashSet<Key>.Empty);
}

public sealed record Settlement(IO<Unit> Accept, IO<Unit> Discard) : Monoid<Settlement> {
    public static Settlement Empty { get; } = new(unitIO, unitIO);

    public Settlement Combine(Settlement rhs) => new(Accept >> rhs.Accept, Discard >> rhs.Discard);
}

public sealed record StateReading<T>(IO<T> Read, Source<Unit> Changed) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Edit {
    public static Edit<T> To<T>(EditPhase phase, T value) where T : notnull => new(phase, _ => value) { Value = value };
}

public static class Store {
    public static IO<Store<T>> Open<T>(StateSource<T> source, QuantityFormat format) where T : notnull => Store<T>.Opened(source, format);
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

    public static StateSource<T> Deferred<T>(StateSource<T> source) where T : notnull {
        Atom<Seq<Commit<T>>> pending = Atom(Seq<Commit<T>>());
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        IO<Seq<T>> read =
            from targets in source.Read
            from held in pending.ValueIO
            select held.Fold(targets, static (shown, commit) => shown.Traverse(commit.Change).As().IfFail(shown));
        Settlement settlement = new Settlement(
            pending.ValueIO.Bind(held => held.MapM(commit => source.Write(commit) >> pending.SwapIO(static rest => rest.Tail))).Map(static _ => unit),
            pending.SwapIO(static _ => Seq<Commit<T>>()).Bind(_ => drafted.Post(unit))).Combine(source.Settlement);
        return new(
            read,
            Source.merge(source.Changed, drafted.Source),
            commit =>
                from shown in read
                from _ in IO.lift(() => shown.Traverse(commit.Change).As())
                from __ in pending.SwapIO(held => held.Add(commit))
                from ___ in drafted.Post(unit)
                select unit) { Settlement = settlement, Locked = source.Locked };
    }

    public static StateSource<T> Revertible<T>(StateSource<T> source) where T : notnull {
        Atom<Option<Seq<T>>> opening = Atom(Option<Seq<T>>.None);
        IO<Unit> forgotten = opening.SwapIO(static _ => None).Map(static _ => unit);
        return source with {
            Settlement = new Settlement(
                forgotten,
                opening.ValueIO.Bind(held => held.Traverse(first =>
                    from now in source.Read
                    from written in source.Write(new Commit<T>(nameof(Revertible), value =>
                        now.Zip(first).Find(pair => EqualityComparer<T>.Default.Equals(pair.First, value)).Map(static pair => pair.Second).IfNone(value)))
                    select unit).As()).Bind(_ => forgotten)).Combine(source.Settlement),
            Write = commit =>
                from read in source.Read
                from held in opening.SwapIO(prior => prior || Some(read))
                from written in source.Write(commit)
                select unit,
        };
    }

    public static StateSource<T> Merged<T>(Seq<StateSource<T>> sources) where T : notnull
        => sources switch {
            [var only] => only,
            _ => new(
                sources.MapM(static source => source.Read).Map(static held => held.Flatten().Strict()),
                Source.merge(sources.Map(static source => source.Changed)),
                commit => sources.MapM(source => source.Write(commit)).Map(static _ => unit)) {
                Settlement = Monoid.combine(sources.Map(static source => source.Settlement)),
                Locked = sources.MapM(static source => source.Locked).Map(static held => held.Fold(LanguageExt.HashSet<Key>.Empty, static (all, next) => all.Union(next))),
            },
        };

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
                select unit) {
            Settlement = first.Settlement.Combine(second.Settlement),
        };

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
                select unit) {
            Settlement = source.Settlement,
        };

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

public sealed class Settlements {
    private readonly Atom<Seq<Settlement>> _open = Atom(Seq<Settlement>());

    public IO<Unit> Accept => Joined.Bind(static joined => joined.Accept);

    public IO<Unit> Discard => Joined.Bind(static joined => joined.Discard);

    private IO<Settlement> Joined => _open.ValueIO.Map(static open => Monoid.combine(open));

    public IO<StateSource<T>> Opened<T>(StateSource<T> source) where T : notnull
        => use(
                _open.SwapIO(open => open.Add(source.Settlement)).Map(_ => source.Settlement),
                settlement => _open.SwapIO(open => open.Filter(held => !ReferenceEquals(held, settlement))).Map(static _ => unit))
            .Map(_ => source);
}

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private static readonly Func<T, Fin<T>> s_kept = static value => value;

    private readonly StateSource<T> _source;
    private readonly QuantityFormat _format;
    private readonly Atom<Held> _held;
    private readonly Atom<Option<ForkIO<Unit>>> _following = Atom(Option<ForkIO<Unit>>.None);
    private readonly Atom<Option<Seq<(Property<T> Property, Edit<T> Edit)>>> _joined = Atom(Option<Seq<(Property<T> Property, Edit<T> Edit)>>.None);
    private readonly Conduit<Snapshot<T>, Snapshot<T>> _changes = Conduit.make(Buffer<Snapshot<T>>.Newest(1));

    private Store(StateSource<T> source, QuantityFormat format, Seq<T> targets) => (_source, _format, _held) = (source, format, Atom(new Held(targets)));

    public IO<Snapshot<T>> Now => _held.ValueIO.Bind(Shown);

    public Source<Snapshot<T>> Changed => _changes.Source;

    // --- [LIFETIME]

    internal static IO<Store<T>> Opened(StateSource<T> source, QuantityFormat format)
        => from targets in source.Read
           let store = new Store<T>(source, format, targets)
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

    public IO<Unit> Together(IO<Unit> edits)
        => from opened in _joined.SwapIO(static _ => Some(Seq<(Property<T> Property, Edit<T> Edit)>()))
           from joined in edits.Bind(_ => _joined.ValueIO).Ensuring(_joined.SwapIO(static _ => None))
           from kept in joined.Bind(static rows => rows.Last.Map(last => (last.Property, Edit: last.Edit with { Change = value => rows.FoldM(value, static (held, row) => row.Edit.Change(held)).As() })))
               .Traverse(last => Kept(last.Property, last.Edit)).As()
           select unit;

    private IO<Unit> Edited(Property<T> property, Edit<T> edit)
        => _joined.SwapIO(held => held.Map(rows => rows.Add((property, edit)))).Bind(held => held.IsSome ? unitIO : Kept(property, edit));

    private IO<Unit> Kept(Property<T> property, Edit<T> edit)
        => from held in _held.SwapIO(held => Next(held, property, edit))
           from _ in held.Writes.MapM(Written)
           from __ in held.Writes switch {
               { IsEmpty: true } => Shown(held).Bind(_changes.Post),
               _ => Followed,
           }
           select unit;

    private IO<Unit> Written((Key Key, Commit<T> Commit) write)
        => _source.Write(write.Commit).IfFail(error => _held.SwapIO(held => held with { Refused = held.Refused.AddOrUpdate(write.Key, error) }).Map(static _ => unit));

    private IO<Unit> Followed
        => from targets in _source.Read
           from held in _held.SwapIO(held => held with { Source = targets, Writes = [] })
           from shown in Shown(held)
           from _ in _changes.Post(shown)
           select unit;

    private IO<Snapshot<T>> Shown(Held held)
        => _source.Locked.Map(locked => new Snapshot<T>(held.Draft.Bind(draft => held.Source.Traverse(draft.Shown).As().ToOption()).IfNone(held.Source), Edited) {
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Property.Key),
            Locked = locked,
            Format = _format,
        });

    // --- [TRANSITIONS]

    private Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(draft => Pending(held, draft)) };

    private Seq<(Key Key, Commit<T> Commit)> Pending(Held held, Draft draft) => draft.Pending ? [Named(held, draft.Property, draft.Steps)] : [];

    private (Key Key, Commit<T> Commit) Named(Held held, Property<T> property, Func<T, Fin<T>> change)
        => (property.Key, new Commit<T>(held.Source.Head.Bind(target => change(target).ToOption()).Map(next => property.Said(next, _format)).IfNone(property.Name), change));

    private Held Next(Held held, Property<T> property, Edit<T> edit) {
        Held open = held.Draft.Filter(kept => kept.Property.Key == property.Key).Map(_ => held with { Writes = [] }).IfNone(() => Ended(held));
        Draft draft = open.Draft.IfNone(() => new Draft(property, s_kept, s_kept, Pending: false));
        Func<T, Fin<T>> next = value => draft.Steps(value).Bind(edit.Change);
        return edit.Phase.Switch(
            (Store: this, Held: held, Open: open, Draft: draft, Next: next, Moved: open.Source.Traverse(next).As(), Cleared: open.Refused.Remove(property.Key), Property: property),
            begin: static state => state.Store.Ended(state.Held) with {
                Draft = new Draft(state.Property, s_kept, s_kept, Pending: false),
                Refused = state.Held.Refused.Remove(state.Property.Key),
            },
            preview: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Shown = state.Next }, Refused = state.Cleared })
                .IfFail(_ => state.Open with { Draft = state.Draft }),
            step: static state => state.Moved
                .Map(_ => state.Open with { Draft = state.Draft with { Steps = state.Next, Shown = state.Next, Pending = true }, Refused = state.Cleared })
                .IfFail(error => state.Open with { Draft = state.Draft, Refused = state.Open.Refused.AddOrUpdate(state.Property.Key, error) }),
            commit: static state => state.Moved
                .Map(moved => state.Open with {
                    Draft = None,
                    Writes = state.Open.Writes + (moved == state.Open.Source ? [] : Seq(state.Store.Named(state.Open, state.Property, state.Next))),
                    Refused = state.Cleared,
                })
                .IfFail(error => state.Open with {
                    Draft = None,
                    Writes = state.Open.Writes + state.Store.Pending(state.Open, state.Draft),
                    Refused = state.Open.Refused.AddOrUpdate(state.Property.Key, error),
                }),
            cancel: static state => state.Open with { Draft = None, Refused = state.Cleared });
    }

    private sealed record Draft(Property<T> Property, Func<T, Fin<T>> Steps, Func<T, Fin<T>> Shown, bool Pending);

    private sealed record Held(Seq<T> Source) {
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(Key Key, Commit<T> Commit)> Writes { get; init; }
    }
}
