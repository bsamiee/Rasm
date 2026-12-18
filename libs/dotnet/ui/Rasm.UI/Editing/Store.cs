using System.Globalization;
using System.Threading.Channels;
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
    internal Option<Func<T, Fin<T>>> Border { get; init; }

    public Fin<T> From(Option<T> current) => (current || Value).ToFin(Fault.Of(UIReason.Missing, typeof(T))).Bind(Change);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull => new(Phase, outer => From(read(outer)).Bind(next => write(outer, next)));
}

public sealed record Snapshot<T>(Seq<T> Targets, Func<Property<T>, Edit<T>, IO<Unit>> Edited) where T : notnull {
    internal Option<Seq<T>> Committed { get; init; }
    public Option<T> Default { get; init; }
    public HashMap<Key, Error> Refused { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Held { get; init; }
    public HashSet<Key> Locked { get; init; }
    public QuantityFormat Format { get; init; } = new(CultureInfo.InvariantCulture);
}

public sealed record Commit<T>(string Name, Func<T, Fin<T>> Change) where T : notnull;

public sealed record StateSource<T>(IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull {
    internal Seq<StateSource<T>> Sources { get; init; }
    public Settlement Settlement { get; init; } = Settlement.Empty;
    public IO<HashSet<Key>> Locked { get; init; } = IO.pure(LanguageExt.HashSet<Key>.Empty);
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

    private static Channel<object> Gate() {
        Channel<object> gate = Channel.CreateBounded<object>(1);
        ignore(gate.Writer.TryWrite(new object()));
        return gate;
    }

    private static IO<TResult> Serial<TResult>(Channel<object> gate, IO<TResult> body)
        => use(IO.liftVAsync(env => gate.Reader.ReadAsync(env.Token)), token => IO.lift(() => ignore(gate.Writer.TryWrite(token))))
            .Bind(_ => body)
            .Bracket();

    public static StateSource<T> Deferred<T>(StateSource<T> source) where T : notnull {
        Atom<Seq<Commit<T>>> pending = Atom(Seq<Commit<T>>());
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        Channel<object> gate = Gate();

        IO<Seq<T>> read =
            from targets in source.Read
            from held in pending.ValueIO
            from shown in IO.lift(held.FoldM(targets, static (values, commit) => values.TraverseM(commit.Change)).As())
            select shown;

        IO<Unit> accept = pending.ValueIO.Bind(held => held.FoldM(unit, (_, commit) =>
            (source.Write(commit) >> pending.SwapIO(static rest => rest.Tail).Map(static _ => unit)).Uninterrupted));

        return new(
            Serial(gate, read),
            Source.merge(source.Changed, drafted.Source),
            commit => Serial(gate,
                from shown in read
                from admitted in IO.lift(shown.FoldM(unit, (_, value) => commit.Change(value).Map(static _ => unit)).As())
                from queued in pending.SwapIO(held => held.Add(commit))
                from posted in drafted.Post(unit)
                select unit)) {
            Settlement = new Settlement(
                Serial(gate, accept >> source.Settlement.Accept),
                Serial(gate, pending.SwapIO(static _ => Seq<Commit<T>>()).Bind(_ => drafted.Post(unit)) >> source.Settlement.Discard)),
            Locked = source.Locked,
        };
    }

    public static StateSource<T> Revertible<T>(StateSource<T> source) where T : notnull
        => source.Sources.IsEmpty ? Recorded(source) : Merged(source.Sources.Map(static part => Revertible(part)).Strict());

    private static StateSource<T> Recorded<T>(StateSource<T> source) where T : notnull {
        Channel<object> gate = Gate();
        Atom<Option<Seq<T>>> opening = Atom(Option<Seq<T>>.None);
        IO<Unit> forgotten = opening.SwapIO(static _ => None).Map(static _ => unit);
        IO<Unit> discard = opening.ValueIO.Bind(held => held.Traverse(first =>
            from now in source.Read
            from same in IO.lift(Fault.Unless(now.Count == first.Count, UIReason.Missing, (first.Count, now.Count)))
            let originals = now.Zip(first).ToLookup(static pair => pair.First, static pair => pair.Second)
            from unique in IO.lift(Fault.Unless(originals.All(static values => !values.Distinct().Skip(1).Any()), UIReason.Repeated, now))
            from written in source.Write(new Commit<T>(nameof(Revertible), value =>
                toSeq(originals[value]).Head.ToFin(Fault.Of(UIReason.Missing, value))))
            select unit).As()).Bind(_ => forgotten);
        return source with {
            Settlement = new Settlement(
                Serial(gate, source.Settlement.Accept >> forgotten),
                Serial(gate, discard >> source.Settlement.Discard)),
            Write = commit => Serial(gate,
                from first in source.Read
                from saved in (source.Write(commit) >> opening.SwapIO(held => held || Some(first.Strict()))).Uninterrupted
                select unit),
        };
    }

    public static StateSource<T> Merged<T>(Seq<StateSource<T>> sources) where T : notnull
        => sources switch {
            [var only] => only,
            _ => new(
                sources.MapM(static source => source.Read).Map(static held => held.Flatten().Strict()),
                Source.merge(sources.Map(static source => source.Changed)),
                commit =>
                    from held in sources.MapM(static source => source.Read)
                    from admitted in IO.lift(held.Flatten().Strict().TraverseM(commit.Change).As())
                    from written in sources.MapM(source => source.Write(commit))
                    select unit) {
                Sources = sources,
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
                from staged in IO.lift((
                        Staged(first, commit.Name, ones, one => Agreed(one, twos.Map(two => commit.Change(combine(one, two)).Map(state => split(state).Item1)))),
                        Staged(second, commit.Name, twos, two => Agreed(two, ones.Map(one => commit.Change(combine(one, two)).Map(state => split(state).Item2)))))
                    .Apply(static (left, right) => left >> right).As())
                from written in staged
                select unit) {
            Settlement = first.Settlement.Combine(second.Settlement),
            Locked = from left in first.Locked from right in second.Locked select left.Union(right),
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
                from staged in IO.lift(Staged(source, commit.Name, ones, one => commit.Change(combine(one, read)).Map(split)))
                from written in staged
                select unit) {
            Settlement = source.Settlement,
            Locked = source.Locked,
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

    private static Fin<IO<Unit>> Staged<T>(StateSource<T> part, string name, Seq<T> held, Func<T, Fin<T>> change) where T : notnull
        => held.TraverseM(change).As().Map(next => when(next != held, part.Write(new Commit<T>(name, change))).As());

    private static Fin<T> Agreed<T>(T held, Seq<Fin<T>> projected) where T : notnull
        => projected.Traverse(static result => result).As().Bind(values => values.Distinct() switch {
            [] => Fin.Succ(held),
            [var only] => only,
            var many => Fault.Of(UIReason.Unfit, (held, many)),
        });
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Settlements {
    private readonly Atom<Seq<(Guid Id, Settlement Value)>> _open = Atom(Seq<(Guid Id, Settlement Value)>());

    public IO<Unit> Accept => Joined.Bind(static joined => joined.Accept);

    public IO<Unit> Discard => Joined.Bind(static joined => joined.Discard);

    private IO<Settlement> Joined => _open.ValueIO.Map(static open => Monoid.combine(open.Map(static held => held.Value)));

    public IO<StateSource<T>> Opened<T>(StateSource<T> source) where T : notnull
        => use(
                from id in IO.lift(Guid.NewGuid)
                from opened in _open.SwapIO(open => open.Add((id, source.Settlement)))
                select id,
                id => _open.SwapIO(open => open.Filter(held => held.Id != id)).Map(static _ => unit))
            .Map(_ => source);
}

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private readonly StateSource<T> _source;
    private readonly QuantityFormat _format;
    private readonly Atom<Held> _held;
    private readonly Atom<Option<ForkIO<Unit>>> _following = Atom(Option<ForkIO<Unit>>.None);
    private readonly Atom<Option<Seq<(Property<T> Property, Edit<T> Edit)>>> _joined = Atom(Option<Seq<(Property<T> Property, Edit<T> Edit)>>.None);
    private readonly Lock _changeGate = new();
    private Option<(Option<Snapshot<T>> Latest, HashSet<Channel<Snapshot<T>>> Subscribers)> _changes =
        Some((Option<Snapshot<T>>.None, HashSet<Channel<Snapshot<T>>>()));

    private Store(StateSource<T> source, QuantityFormat format, Seq<T> targets) => (_source, _format, _held) = (source, format, Atom(new Held(targets)));

    public IO<Snapshot<T>> Now => _held.ValueIO.Bind(Shown);

    public IO<Unit> Refresh() => Followed;

    public Source<Snapshot<T>> Changed
        => new(SourceT.liftIO<IO, Channel<Snapshot<T>>>(use(Subscribed, Unsubscribed))
            .Bind(static channel => SourceT.lift<IO, Snapshot<T>>(channel)));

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
            select unit).Ensuring(IO.lift(Completed)).RunSafe());

    private Channel<Snapshot<T>> Subscribed() {
        Channel<Snapshot<T>> channel = Channel.CreateBounded<Snapshot<T>>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropOldest });
        lock (_changeGate) {
            _ = _changes.Match(held => held.Latest.Iter(latest => ignore(channel.Writer.TryWrite(latest))), () => ignore(channel.Writer.TryComplete()));
            _changes = _changes.Map(held => (held.Latest, held.Subscribers.Add(channel)));
        }

        return channel;
    }

    private void Unsubscribed(Channel<Snapshot<T>> channel) {
        lock (_changeGate) _changes = _changes.Map(held => (held.Latest, held.Subscribers.Remove(channel)));
        _ = channel.Writer.TryComplete();
    }

    private IO<Unit> Published(Snapshot<T> snapshot)
        => IO.lift(() => {
            lock (_changeGate) {
                _changes.Iter(held => held.Subscribers.Iter(channel => ignore(channel.Writer.TryWrite(snapshot))));
                _changes = _changes.Map(held => (Some(snapshot), held.Subscribers));
            }
        });

    private void Completed() {
        lock (_changeGate) {
            _changes.Iter(static held => held.Subscribers.Iter(static channel => ignore(channel.Writer.TryComplete())));
            _changes = None;
        }
    }

    // --- [EDITS]

    public IO<Unit> Together(IO<Unit> edits)
        => from opened in _joined.SwapIO(static _ => Some(Seq<(Property<T> Property, Edit<T> Edit)>()))
           from joined in edits.Bind(_ => _joined.ValueIO).Ensuring(_joined.SwapIO(static _ => None))
           from kept in joined.Bind(static rows => rows.Last.Map(last => (last.Property, Edit: new Edit<T>(last.Edit.Phase,
               value => rows.FoldM(value, static (held, row) => row.Edit.Change(held)).As()) {
               Border = rows.Exists(static row => row.Edit.Border.IsSome)
                   ? Some<Func<T, Fin<T>>>(value => rows.FoldM(value, static (held, row) => row.Edit.Border.IfNone(row.Edit.Change)(held)).As())
                   : None,
           })))
               .Traverse(last => Kept(last.Property, last.Edit)).As()
           select unit;

    private IO<Unit> Edited(Property<T> property, Edit<T> edit) => _joined.SwapIO(held => held.Map(rows => rows.Add((property, edit)))).Bind(held => held.IsSome ? unitIO : Kept(property, edit));

    private IO<Unit> Kept(Property<T> property, Edit<T> edit)
        => from held in _held.SwapIO(held => Next(held, property, edit))
           from _ in held.Writes.MapM(Written)
           from __ in held.Writes switch {
               { IsEmpty: true } => Shown(held).Bind(Published),
               _ => Followed,
           }
           select unit;

    private IO<Unit> Written((Key Key, Commit<T> Commit) write)
        => _source.Write(write.Commit).IfFail(error => _held.SwapIO(held => held with { Refused = held.Refused.AddOrUpdate(write.Key, error) }).Map(static _ => unit));

    private IO<Unit> Followed
        => from targets in _source.Read
           from held in _held.SwapIO(held => held.Updated(targets))
           from shown in Shown(held)
           from _ in Published(shown)
           select unit;

    private IO<Snapshot<T>> Shown(Held held)
        => _source.Locked.Map(locked => new Snapshot<T>(held.Draft.Map(static draft => draft.Shown).IfNone(held.Source), Edited) {
            Committed = held.Draft.Map(_ => held.Source),
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Property.Key),
            Locked = locked,
            Format = _format,
        });

    // --- [TRANSITIONS]

    private Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(draft => Pending(held, draft)) };

    private Seq<(Key Key, Commit<T> Commit)> Pending(Held held, Draft draft)
        => draft.Steps.IsEmpty ? [] : [Named(draft.Property,
            draft.Preview.IsNone ? draft.Shown.Head : held.Source.Head.Bind(target => draft.Accumulated(target).ToOption()), draft.Accumulated)];

    private (Key Key, Commit<T> Commit) Named(Property<T> property, Option<T> first, Func<T, Fin<T>> change)
        => (property.Key, new Commit<T>(first.Map(next => property.Said(next, _format)).IfNone(property.Name), change));

    private Held Next(Held held, Property<T> property, Edit<T> edit) {
        Key key = property.Key;
        bool owns = held.Draft.Exists(draft => draft.Property.Key == key);
        if (!owns && edit.Phase == EditPhase.Cancel) return held with { Refused = held.Refused.Remove(key), Writes = [] };
        Held open = owns && edit.Phase != EditPhase.Begin
            ? held with { Writes = [] }
            : Ended(held);
        Draft draft = open.Draft.IfNone(() => new Draft(property, open.Source));
        Func<T, Fin<T>> change = value => draft.Accumulated(value).Bind(edit.Change);
        Fin<Seq<T>> moved = edit.Phase == EditPhase.Cancel
            ? open.Source
            : open.Source.TraverseM(change).As();
        Held settled = open with {
            Refused = moved.Match(Succ: _ => open.Refused.Remove(key), Fail: error => open.Refused.AddOrUpdate(key, error)),
        };
        return edit.Phase.Switch(
            (Store: this, Property: property, Edit: edit, Held: settled, Draft: draft, Change: change, Moved: moved.ToOption()),
            begin: static state => state.Held with { Draft = Previewed(state.Held, state.Draft, state.Edit, state.Moved) },
            preview: static state => state.Held with { Draft = Previewed(state.Held, state.Draft, state.Edit, state.Moved) },
            step: static state => state.Held with {
                Draft = state.Moved.Map(targets => state.Draft with { Steps = state.Draft.Steps.Add(state.Edit.Change), Preview = None, Shown = targets }).IfNone(state.Draft),
            },
            commit: static state => state.Held with {
                Draft = None,
                Writes = state.Held.Writes + state.Moved.Match(
                    Some: targets => targets == state.Held.Source ? [] : Seq(state.Store.Named(state.Property, targets.Head, state.Change)),
                    None: () => state.Store.Pending(state.Held, state.Draft)),
            },
            cancel: static state => state.Held with { Draft = None });
    }

    private static Draft Previewed(Held held, Draft draft, Edit<T> edit, Option<Seq<T>> moved)
        => moved.Map(targets => draft with { Preview = edit.Change, Shown = targets })
            .IfNone(() => edit.Border
                .Bind(border => held.Source.TraverseM(target => draft.Accumulated(target).Bind(border)).As().ToOption()
                    .Map(targets => draft with { Preview = border, Shown = targets }))
                .IfNone(draft));

    private sealed record Draft(Property<T> Property, Seq<T> Shown) {
        internal Seq<Func<T, Fin<T>>> Steps { get; init; }
        internal Option<Func<T, Fin<T>>> Preview { get; init; }

        internal Fin<T> Accumulated(T value) => Steps.FoldM(value, static (held, change) => change(held)).As();

        internal Fin<T> Replayed(T value) => Preview.Fold(Accumulated(value), static (held, preview) => held.Bind(preview));
    }

    private sealed record Held(Seq<T> Source) {
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(Key Key, Commit<T> Commit)> Writes { get; init; }

        internal Held Updated(Seq<T> targets) {
            Held current = this with { Source = targets, Writes = [] };
            return Draft.Filter(_ => targets != Source).Map(draft => targets.TraverseM(draft.Replayed).As().Match(
                Succ: shown => current with { Draft = draft with { Shown = shown } },
                Fail: error => current with {
                    Draft = draft with { Shown = targets },
                    Refused = Refused.AddOrUpdate(draft.Property.Key, error),
                })).IfNone(current);
        }
    }
}
