using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using LanguageExt.ClassInstances;
using Rasm.Editing.Quantities;
using Rasm.Traversals;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Commit<T>(string Name, Func<Key, T, Fin<T>> Changed) where T : notnull {
    public Commit(string name, Func<T, Fin<T>> change) : this(name, (_, value) => change(value)) => Uniform = Some(change);

    public Func<Key, T, Fin<T>> Changed {
        get;
        init => (field, Uniform) = (value, None);
    } = Changed;

    private Option<Func<T, Fin<T>>> Uniform { get; init; }
    public Option<HashSet<Key>> Selection { get; init; }
    internal bool Exact { get; init; }
    internal bool IsUniform => Uniform.IsSome && Selection.IsNone;

    public Fin<T> Change(T value) => Uniform.Filter(_ => IsUniform).ToFin(Fault.Of(EditingReason.Missing, Name)).Bind(change => change(value));

    public Fin<T> Change(Key target, T value)
        => Selection.ForAll(selected => selected.Contains(target)) ? Changed(target, value)
            : Exact ? Fault.Of(EditingReason.Order, target) : value;

    internal Fin<Unit> Requires(Seq<Key> targets) => Selection.Match(
        Some: selected => Fault.Unless(selected.IsSubsetOf(toHashSet(targets)), EditingReason.Order, selected),
        None: static () => unit);
}

public sealed record Target<T>(Key Identity, T Value) where T : notnull;

public sealed record StateSource<T>(IO<Seq<Target<T>>> Targets, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull {
    internal bool Positional { get; init; }
    public bool Atomic { get; init; }

    [Description("Writes what a deferred source holds back, and ends what a revertible one could still restore")]
    public IO<Unit> Accept { get; init; } = unitIO;

    [Description("Drops what a deferred source holds back, and restores what a revertible one has written")]
    public IO<Unit> Discard { get; init; } = unitIO;

    public IO<HashSet<Key>> Locked { get; init; } = IO.pure(HashSet<Key>());

    [Description("Opens an editor over this state, with its drafts, previews and refusals")]
    public IO<Store<T>> Open(QuantityFormat format) => Store<T>.Opened(this, format);

    public IO<Seq<T>> Read => Targets.Map(static targets => targets.Map(static target => target.Value).Strict());

    public StateSource<T> Displayed(Func<T, IO<T>> present)
        => this with { Targets = Targets.Bind(targets => targets.MapM(target => present(target.Value).Map(value => target with { Value = value }))) };
}

public sealed record StateReading<T>(IO<T> Read, Source<Unit> Changed) where T : notnull;

internal sealed class Broadcast<T>(bool replay = false) where T : notnull {
    private sealed record UntilEnd : TransducerM<IO, Option<T>, T> {
        public override ReducerM<IO, Option<T>, TState> Reduce<TState>(ReducerM<IO, T, TState> reducer)
            => (state, item) => item.Match(
                Some: value => reducer(state, value),
                None: () => Reduced.DoneIO(state));
    }

    private readonly Lock _gate = new();
    private Option<(Option<T> Latest, HashSet<Channel<T>> Subscribers)> _state =
        Some((Option<T>.None, HashSet<Channel<T>>()));

    internal Source<T> Source
        => new(SourceT.liftIO<IO, Channel<T>>(use(Subscribed, Unsubscribed))
            .Bind(static channel => SourceT.foreverM(IO.liftVAsync(async env =>
                await channel.Reader.WaitToReadAsync(env.Token).ConfigureAwait(false)
                    ? Some(await channel.Reader.ReadAsync(env.Token).ConfigureAwait(false))
                    : None)).Transform(new UntilEnd())));

    internal IO<Unit> Publish(T value)
        => IO.lift(() => {
            lock (_gate) {
                _state.Iter(held => held.Subscribers.Iter(channel => ignore(channel.Writer.TryWrite(value))));
                _state = replay ? _state.Map(held => (Some(value), held.Subscribers)) : _state;
            }
        });

    internal void Complete() {
        lock (_gate) {
            _state.Iter(static held => held.Subscribers.Iter(static channel => ignore(channel.Writer.TryComplete())));
            _state = None;
        }
    }

    private Channel<T> Subscribed() {
        Channel<T> channel = Channel.CreateBounded<T>(new BoundedChannelOptions(1) {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
        });
        lock (_gate) {
            _ = _state.Match(
                Some: held => held.Latest.Iter(latest => ignore(channel.Writer.TryWrite(latest))),
                None: () => ignore(channel.Writer.TryComplete()));
            _state = _state.Map(held => (held.Latest, held.Subscribers.Add(channel)));
        }

        return channel;
    }

    private void Unsubscribed(Channel<T> channel) {
        lock (_gate) _state = _state.Map(held => (held.Latest, held.Subscribers.Remove(channel)));
        _ = channel.Writer.TryComplete();
    }
}

internal sealed class SerialGate {
    private readonly Channel<Unit> _slot = Channel.CreateBounded<Unit>(1);
    private readonly AsyncLocal<StrongBox<bool>?> _turn = new();
    private readonly Type _state;

    internal SerialGate(Type state) {
        _state = state;
        _ = _slot.Writer.TryWrite(unit);
    }

    internal bool IsEntered => _turn.Value is { } turn && Volatile.Read(ref turn.Value);

    internal IO<T> Run<T>(IO<T> body)
        => IO.lift(() => Fault.Unless(!IsEntered, EditingReason.Order, _state)).Bind(_ => Queued(body));

    internal IO<T> Queued<T>(IO<T> body)
        => IO.liftVAsync(async env => {
            Unit slot = await _slot.Reader.ReadAsync(env.Token).ConfigureAwait(true);
            StrongBox<bool> turn = new(value: true);
            _turn.Value = turn;
            try {
                return await body.Bracket().RunAsync(env).ConfigureAwait(true);
            } finally {
                Volatile.Write(ref turn.Value, value: false);
                _ = _slot.Writer.TryWrite(slot);
            }
        });
}

[Description("Sources a dialog has open, accepted or discarded together")]
public sealed class Settlements {
    private readonly Atom<Seq<(Guid Id, IO<Unit> Accept, IO<Unit> Discard)>> _open = Atom(Seq<(Guid Id, IO<Unit> Accept, IO<Unit> Discard)>());

    public IO<Unit> Accept => _open.ValueIO.Bind(static open => open.IterM(static held => held.Accept));

    public IO<Unit> Discard => _open.ValueIO.Bind(static open => open.Fold(unitIO, static (rest, held) => held.Discard.Ensuring(rest)));

    public IO<StateSource<T>> Opened<T>(StateSource<T> source) where T : notnull
        => use(
                from id in IO.lift(Guid.NewGuid)
                from opened in _open.SwapIO(open => open.Add((id, source.Accept, source.Discard)))
                select id,
                id => _open.SwapIO(open => open.Filter(held => held.Id != id)).Map(static _ => unit))
            .Map(_ => source);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateSource {
    internal sealed record Prepared(IO<Unit> Write, IO<Unit> Revert, bool Atomic);

    // --- [SOURCES]

    public static StateSource<T> Held<T>(T initial) where T : notnull => Held(Seq(new Target<T>(new Key.Ordinal(0), initial)));

    public static StateSource<T> Held<T>(Seq<Target<T>> initial) where T : notnull {
        Seq<Target<T>> strict = initial.Strict();
        Atom<(Seq<Target<T>> Values, Option<Error> Refused)> held = Atom((Values: strict, Refused: Option<Error>.None));
        Broadcast<Unit> changes = new(replay: true);

        return new(
            held.ValueIO.Map(static state => state.Values),
            changes.Source,
            commit => held.SwapIO(state => Changed(state.Values, commit)
                    .Map(next => (Values: next.Strict(), Refused: Option<Error>.None))
                    .IfFail(error => (state.Values, Some(error))))
                .Bind(state => state.Refused.Match(Some: IO.fail<Unit>, None: () => changes.Publish(unit))).Uninterrupted) { Atomic = true };
    }

    public static StateSource<T> Of<T>(IO<T> read, Source<Unit> changed, Func<Commit<T>, IO<Unit>> write) where T : notnull
        => Of(read.Map(static value => Seq(value)), changed, write);

    public static StateSource<T> Of<T>(IO<Seq<T>> read, Source<Unit> changed, Func<Commit<T>, IO<Unit>> write) where T : notnull {
        IO<Seq<Target<T>>> targets = read.Map(static values => values.Map(static (value, index) => new Target<T>(new Key.Ordinal((uint)index), value)).Strict());
        return new(
            targets,
            changed,
            commit => (commit.IsUniform ? IO.pure(commit) : targets.Bind(held => IO.lift(
                Changed(held, commit).Bind(next => Replaced(held, next)).Map(change => new Commit<T>(commit.Name, change))))).Bind(write)) { Positional = true };
    }

    public static StateSource<T> Deferred<T>(StateSource<T> source) where T : notnull {
        Atom<Seq<Commit<T>>> pending = Atom(Seq<Commit<T>>());
        Broadcast<Unit> drafted = new();
        SerialGate gate = new(typeof(T));

        Commit<T> Admitted(Commit<T> commit, Seq<Target<T>> shown)
            => source.Positional ? commit : commit with { Selection = commit.Selection || Some(toHashSet(shown.Map(static target => target.Identity))), Exact = false };

        IO<Seq<Target<T>>> preview =
            from targets in source.Targets
            from held in pending.ValueIO
            from shown in IO.lift(held.FoldM(targets, static (values, commit) => Changed(values, commit)).As())
            select shown;
        IO<Unit> accept = pending.ValueIO.Bind(held => held.FoldM(unit, (_, commit) =>
            (source.Write(commit) >> pending.SwapIO(static rest => rest.Tail).Map(static _ => unit)).Uninterrupted));
        return new(
            gate.Run(preview),
            Source.merge(source.Changed, drafted.Source),
            commit => gate.Run(
                from shown in preview
                from admitted in IO.lift(Changed(shown, commit))
                from queued in pending.SwapIO(held => held.Add(Admitted(commit, shown))).Bind(_ => drafted.Publish(unit)).Uninterrupted
                select unit)) {
            Atomic = source.Atomic,
            Locked = source.Locked,
            Accept = gate.Run(accept >> source.Accept),
            Discard = gate.Run((pending.SwapIO(static _ => Seq<Commit<T>>()).Bind(_ => drafted.Publish(unit)) >> source.Discard).Uninterrupted),
        };
    }

    public static StateSource<T> Revertible<T>(StateSource<T> source) where T : notnull {
        Atom<HashMap<Key, (T Before, T After)>> journal = Atom(HashMap<Key, (T Before, T After)>());
        SerialGate gate = new(typeof(T));
        IO<Unit> Remember(HashMap<Key, (T Before, T After)> next) => journal.SwapIO(_ => next).Map(static _ => unit);

        static HashMap<Key, (T Before, T After)> Recorded(HashMap<Key, (T Before, T After)> held, HashMap<Key, (T Before, T After)> changes)
            => changes.AsIterable().Fold(held, static (all, row) => {
                (T original, T applied) = row.Value;
                T first = all.Find(row.Key).Filter(prior => EqDefault<T>.Equals(prior.After, original)).Map(static prior => prior.Before).IfNone(original);
                return EqDefault<T>.Equals(first, applied) ? all.Remove(row.Key) : all.AddOrUpdate(row.Key, (first, applied));
            });

        static Seq<Target<T>> Originals(Seq<Target<T>> after, HashMap<Key, (T Before, T After)> held)
            => after.Map(target => held.Find(target.Identity).Map(sides => target with { Value = sides.Before }).IfNone(target)).Strict();

        static Fin<bool> Pending(Seq<Target<T>> now, HashMap<Key, (T Before, T After)> held) {
            HashMap<Key, T> present = toHashMap(now.Map(static target => (target.Identity, target.Value)));
            return toSeq(held.AsIterable()).TraverseM(entry => present.Find(entry.Key)
                    .ToFin(Fault.Of(EditingReason.Missing, entry.Key))
                    .Bind(value => Replaced(entry.Key, value, entry.Value.After, entry.Value.Before, reverting: true)
                        .Map(next => !EqDefault<T>.Equals(value, next)))).As()
                .Map(static changes => changes.Exists(static changed => changed));
        }

        return new(
            gate.Run(source.Targets.Map(static targets => targets.Strict())),
            source.Changed,
            commit => gate.Run(
                from before in source.Targets
                from held in journal.ValueIO
                from after in IO.lift(Changed(before, commit))
                let changes = Differences(before, after)
                let recorded = Recorded(held, changes)
                from reversible in IO.lift(source.Positional ? Replaced(after, Originals(after, recorded)).Map(static _ => unit) : unit)
                let edit = Replacing(source, commit.Name, changes)
                from saved in ((edit.Atomic ? edit.Write : edit.Write.Ensuring(outcome => outcome.IsFail
                    ? edit.Revert.Ensuring(restored => restored.IsFail ? Remember(recorded) : unitIO)
                    : unitIO)) >> Remember(recorded)).Uninterrupted
                select unit)) {
            Atomic = source.Atomic,
            Locked = source.Locked,
            Accept = gate.Run((source.Accept >> Remember([])).Uninterrupted),
            Discard = gate.Run(journal.ValueIO.Bind(held => held.IsEmpty ? source.Discard
                : source.Targets.Bind(now => IO.lift(Pending(now, held))).Bind(pending =>
                    (when(pending, Replacing(source, nameof(Revertible), held).Revert).As() >> Remember([]) >> source.Discard).Uninterrupted))),
        };
    }

    public static StateSource<T> Merged<T>(Seq<StateSource<T>> sources) where T : notnull
        => sources switch {
            [var only] => only,
            _ => MergedMany(sources.Strict()),
        };

    private static StateSource<T> MergedMany<T>(Seq<StateSource<T>> sources) where T : notnull {
        SerialGate gate = new(typeof(T));
        Seq<(Key Prefix, StateSource<T> Source)> parts = sources.Map(static (source, index) => (Prefix: (Key)new Key.Ordinal((uint)index), Source: source)).Strict();
        return new(
            parts.MapM(static part => part.Source.Targets.Map(targets =>
                targets.Map(target => target with { Identity = target.Identity.Under(part.Prefix) }))).Map(static all => all.Flatten().Strict()),
            Source.merge(sources.Map(static source => source.Changed)),
            commit => gate.Run(
                from held in parts.MapM(static part => part.Source.Targets.Map(targets => (part.Prefix, part.Source, Targets: targets.Strict())))
                from selected in IO.lift(commit.Requires(held.Bind(part => part.Targets.Map(target => target.Identity.Under(part.Prefix)))))
                from prepared in IO.lift(held.TraverseM(part => Staged(part.Source, commit.Name, part.Targets,
                    (id, value) => commit.Change(id.Under(part.Prefix), value))).As())
                from written in AppliedTogether(prepared)
                select unit)) {
            Accept = sources.IterM(static source => source.Accept),
            Discard = sources.Fold(unitIO, static (rest, source) => source.Discard.Ensuring(rest)),
            Locked = sources.MapM(static source => source.Locked).Map(static held => held.Fold(HashSet<Key>(), static (all, next) => all.Union(next))),
        };
    }

    // --- [JOINS]

    public static StateSource<TState> Join<T1, T2, TState>(StateSource<T1> first, StateSource<T2> second, Func<T1, T2, TState> combine, Func<TState, (T1, T2)> split)
        where T1 : notnull where T2 : notnull where TState : notnull {
        SerialGate gate = new(typeof(TState));
        IO<(Seq<Target<T1>> Ones, Seq<Target<T2>> Twos, Seq<(Key One, Key Two, Target<TState> Pair)> Pairs)> read =
            from ones in first.Targets
            from twos in second.Targets
            select (ones.Strict(), twos.Strict(), ones.Bind(left => twos.Map(right =>
                (left.Identity, right.Identity, new Target<TState>(Key.Composed(left.Identity, right.Identity), combine(left.Value, right.Value))))).Strict());
        return new(
            read.Map(static held => held.Pairs.Map(static row => row.Pair).Strict()),
            Source.merge(first.Changed, second.Changed),
            commit => gate.Run(
                from held in read
                from selected in IO.lift(commit.Requires(held.Pairs.Map(static row => row.Pair.Identity)))
                from prepared in IO.lift(held.Pairs
                    .TraverseM(row => commit.Change(row.Pair.Identity, row.Pair.Value).Map(split).Map(next => (row.One, row.Two, Next: next))).As()
                    .Bind(rows => (
                        Staged(first, commit.Name, held.Ones, Agreed(rows.ToLookup(static row => row.One, static row => row.Next.Item1))),
                        Staged(second, commit.Name, held.Twos, Agreed(rows.ToLookup(static row => row.Two, static row => row.Next.Item2))))
                        .Apply(static (left, right) => Seq(left, right)).As()))
                from written in AppliedTogether(prepared)
                select written)) {
            Accept = first.Accept >> second.Accept,
            Discard = second.Discard.Ensuring(first.Discard),
            Locked = from left in first.Locked from right in second.Locked select left.Union(right),
        };
    }

    public static StateSource<TState> Join<T, TRead, TState>(StateSource<T> source, StateReading<TRead> reading, Func<T, TRead, TState> combine, Func<TState, T> split)
        where T : notnull where TRead : notnull where TState : notnull
        => new(
            from ones in source.Targets
            from read in reading.Read
            select ones.Map(one => new Target<TState>(one.Identity, combine(one.Value, read))).Strict(),
            Source.merge(source.Changed, reading.Changed),
            commit =>
                from ones in source.Targets
                from read in reading.Read
                from selected in IO.lift(commit.Requires(ones.Map(static row => row.Identity)))
                from staged in IO.lift(Staged(source, commit.Name, ones.Strict(), (id, one) => commit.Change(id, combine(one, read)).Map(split)))
                from written in AppliedTogether([staged])
                select written) {
            Atomic = source.Atomic,
            Accept = source.Accept,
            Discard = source.Discard,
            Locked = source.Locked,
        };

    public static StateSource<TState> Join<T1, T2, T3, TState>(
        StateSource<T1> first, StateSource<T2> second, StateSource<T3> third, Func<T1, T2, T3, TState> combine, Func<TState, (T1, T2, T3)> split)
        where T1 : notnull where T2 : notnull where T3 : notnull where TState : notnull
        => Join(
            Join(first, second, static (one, two) => (one, two), static pair => pair), third,
            (pair, three) => combine(pair.Item1, pair.Item2, three),
            compose(split, static parts => ((parts.Item1, parts.Item2), parts.Item3)));

    // --- [COMMITS]

    private static Fin<Prepared> Staged<T>(StateSource<T> part, string name, Seq<Target<T>> held, Func<Key, T, Fin<T>> change) where T : notnull
        => Changed(held, change).Map(next => Replacing(part, name, Differences(held, next)));

    internal static Fin<Func<T, Fin<T>>> Replaced<T>(Seq<Target<T>> prior, Seq<Target<T>> next) where T : notnull {
        ILookup<T, T> replacements = prior.Zip(next).ToLookup(static pair => pair.First.Value, static pair => pair.Second.Value);
        Func<T, Fin<T>> change = value => toSeq(replacements[value]).Head.ToFin(Fault.Of(EditingReason.Order, value));
        return Fault.Unless(replacements.All(static values => !values.Distinct().Skip(1).Any()), EditingReason.Repeated, prior).Map(_ => change);
    }

    internal static Fin<Seq<Target<T>>> Changed<T>(Seq<Target<T>> held, Func<Key, T, Fin<T>> change) where T : notnull
        => from unique in Fault.Unless(toHashSet(held.Map(static target => target.Identity)).Count == held.Count, EditingReason.Repeated, held)
           from next in held.TraverseM(target => change(target.Identity, target.Value).Map(value => target with { Value = value })).As()
           select next.Strict();

    internal static Fin<Seq<Target<T>>> Changed<T>(Seq<Target<T>> held, Commit<T> commit) where T : notnull
        => commit.Requires(held.Map(static target => target.Identity)).Bind(_ => Changed(held, commit.Change));

    internal static HashMap<Key, (T Before, T After)> Differences<T>(Seq<Target<T>> held, Seq<Target<T>> next) where T : notnull
        => toHashMap(held.Zip(next).Filter(static pair => !EqDefault<T>.Equals(pair.First.Value, pair.Second.Value))
            .Map(static pair => (pair.First.Identity, (pair.First.Value, pair.Second.Value))));

    internal static Prepared Replacing<T>(StateSource<T> part, string name, HashMap<Key, (T Before, T After)> replacements) where T : notnull
        => replacements.IsEmpty
            ? new Prepared(unitIO, unitIO, Atomic: true)
            : new Prepared(
                IO.lift(() => part.Write(new Commit<T>(name, (id, value) => replacements.Find(id).Match(
                    Some: sides => Replaced(id, value, sides.Before, sides.After),
                    None: () => value)) { Selection = Some(toHashSet(replacements.Keys)) })).Flatten(),
                IO.lift(() => part.Write(new Commit<T>(name, (id, value) => replacements.Find(id).Match(
                    Some: sides => Replaced(id, value, sides.After, sides.Before, reverting: true),
                    None: () => value)) { Selection = Some(toHashSet(replacements.Keys)) })).Flatten(),
                part.Atomic);

    internal static Fin<T> Replaced<T>(object subject, T value, T expected, T replacement, bool reverting = false) where T : notnull
        => EqDefault<T>.Equals(value, expected) || (reverting && EqDefault<T>.Equals(value, replacement))
            ? replacement
            : Fault.Of(EditingReason.Order, (subject, expected, value));

    internal static IO<Unit> AppliedTogether(Seq<Prepared> prepared)
        => prepared.FoldBack(unitIO, static (remaining, edit) =>
            (edit.Atomic ? edit.Write : edit.Write.Ensuring(outcome => outcome.IsFail ? edit.Revert : unitIO))
                .Bind(_ => remaining.Ensuring(outcome => outcome.IsFail ? edit.Revert : unitIO))).Uninterrupted;

    private static Func<Key, T, Fin<T>> Agreed<T>(ILookup<Key, T> projected) where T : notnull
        => (identity, held) => toSeq(projected[identity].Distinct().Take(2)).Strict() switch {
            [] => held,
            [var only] => only,
            var many => Fault.Of(EditingReason.Unfit, (held, many)),
        };
}
