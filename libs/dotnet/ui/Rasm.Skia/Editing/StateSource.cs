using System.Threading.Channels;
using LanguageExt.ClassInstances;
using Rasm.Traversals;

namespace Rasm.Skia.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Commit<T>(string Name, Func<T, Fin<T>> Change) where T : notnull;

public sealed record Target<T>(Key Identity, T Value) where T : notnull;

public sealed record KeyedCommit<T>(string Name, Func<Key, T, Fin<T>> Change) where T : notnull;

public sealed record TargetBoundary<T>(IO<Seq<Target<T>>> Read, Func<KeyedCommit<T>, IO<Unit>> Write) where T : notnull {
    public bool Atomic { get; init; }
}

public sealed record StateSource<T>(IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write) where T : notnull {
    public IO<Seq<T>> Read {
        get;
        init => (field, Keyed) = (value, None);
    } = Read;

    public Func<Commit<T>, IO<Unit>> Write {
        get;
        init => (field, Keyed) = (value, None);
    } = Write;

    internal Seq<StateSource<T>> Sources { get; init; }
    public Option<TargetBoundary<T>> Keyed { get; init; }
    public bool Atomic { get; init; }
    public bool SyncRelease { get; init; }
    public Settlement Settlement { get; init; } = Settlement.Empty;
    public IO<HashSet<Key>> Locked { get; init; } = IO.pure(LanguageExt.HashSet<Key>.Empty);
}

public sealed record Settlement(IO<Unit> Accept, IO<Unit> Discard) : Monoid<Settlement> {
    public static Settlement Empty { get; } = new(unitIO, unitIO);

    public Settlement Combine(Settlement rhs) => new(Accept >> rhs.Accept, Discard >> rhs.Discard);
}

public sealed record StateReading<T>(IO<T> Read, Source<Unit> Changed) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StateSource {

    // --- [SOURCES]

    private static KeyedCommit<T> Keyed<T>(Commit<T> commit) where T : notnull => new(commit.Name, (_, value) => commit.Change(value));

    public static StateSource<T> Held<T>(T initial) where T : notnull => Held(Seq(new Target<T>(new Key.Ordinal(0), initial)));

    public static StateSource<T> Held<T>(Seq<Target<T>> initial) where T : notnull {
        Seq<Target<T>> strict = initial.Strict();
        Atom<(Seq<Target<T>> Values, Option<Error> Refused)> held = Atom((Values: strict, Refused: Option<Error>.None));
        Conduit<Unit, Unit> changes = Conduit.make(Buffer<Unit>.Newest(1));

        IO<Seq<Target<T>>> readKeyed = held.ValueIO.Map(static state => state.Values);
        Func<KeyedCommit<T>, IO<Unit>> writeKeyed = commit =>
            held.SwapIO(state => state.Values
                    .TraverseM(target => commit.Change(target.Identity, target.Value).Map(next => target with { Value = next })).As()
                    .Map(next => (Values: next.Strict(), Refused: Option<Error>.None))
                    .IfFail(error => (state.Values, Some(error))))
                .Bind(state => state.Refused.Match(Some: IO.fail<Unit>, None: () => changes.Post(unit)));

        return Keyed(readKeyed, changes.Source, writeKeyed, atomic: true, syncRelease: true);
    }

    public static StateSource<T> Keyed<T>(
        IO<Seq<Target<T>>> read, Source<Unit> changed, Func<KeyedCommit<T>, IO<Unit>> write, bool atomic = false, bool syncRelease = false)
        where T : notnull
        => new(
            read.Map(static targets => targets.Map(static target => target.Value).Strict()),
            changed,
            commit => write(Keyed(commit))) {
            Keyed = Some(new TargetBoundary<T>(read, write) { Atomic = atomic }),
            Atomic = atomic,
            SyncRelease = syncRelease,
        };

    internal static Channel<object> Gate() {
        Channel<object> gate = Channel.CreateBounded<object>(1);
        ignore(gate.Writer.TryWrite(new object()));
        return gate;
    }

    internal static IO<TResult> Serial<TResult>(Channel<object> gate, IO<TResult> body)
        => use(IO.liftVAsync(env => gate.Reader.ReadAsync(env.Token)), token => IO.lift(() => ignore(gate.Writer.TryWrite(token))))
            .Bind(_ => body)
            .Bracket();

    public static StateSource<T> Deferred<T>(StateSource<T> source) where T : notnull
        => source.Keyed.Match(
            Some: boundary => {
                (IO<Seq<Target<T>>> Read, Source<Unit> Changed, Func<KeyedCommit<T>, IO<Unit>> Write, Settlement Settlement) deferred = Deferred(boundary.Read, boundary.Write, source.Changed, source.Settlement, Changed, Selected);
                return Keyed(deferred.Read, deferred.Changed, deferred.Write, boundary.Atomic, source.SyncRelease) with {
                    Settlement = deferred.Settlement,
                    Locked = source.Locked,
                };
            },
            None: () => {
                (IO<Seq<T>> Read, Source<Unit> Changed, Func<Commit<T>, IO<Unit>> Write, Settlement Settlement) deferred = Deferred(source.Read, source.Write, source.Changed, source.Settlement,
                    static (value, commit) => commit.Change(value), static (_, commit) => commit);
                return new StateSource<T>(deferred.Read, deferred.Changed, deferred.Write) {
                    Atomic = source.Atomic,
                    SyncRelease = source.SyncRelease,
                    Settlement = deferred.Settlement,
                    Locked = source.Locked,
                };
            });

    private static Fin<Target<T>> Changed<T>(Target<T> target, KeyedCommit<T> commit) where T : notnull
        => commit.Change(target.Identity, target.Value).Map(value => target with { Value = value });

    private static KeyedCommit<T> Selected<T>(Seq<Target<T>> targets, KeyedCommit<T> commit) where T : notnull {
        HashSet<Key> identities = toHashSet(targets.Map(static target => target.Identity));
        return commit with { Change = (identity, value) => identities.Contains(identity) ? commit.Change(identity, value) : value };
    }

    private static (IO<Seq<TRow>> Read, Source<Unit> Changed, Func<TCommit, IO<Unit>> Write, Settlement Settlement) Deferred<TRow, TCommit>(
        IO<Seq<TRow>> read, Func<TCommit, IO<Unit>> write, Source<Unit> changed, Settlement settlement,
        Func<TRow, TCommit, Fin<TRow>> apply, Func<Seq<TRow>, TCommit, TCommit> restrict)
        where TRow : notnull where TCommit : notnull {
        Atom<Seq<TCommit>> pending = Atom(Seq<TCommit>());
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        Channel<object> gate = Gate();

        IO<Seq<TRow>> preview =
            from rows in read
            from held in pending.ValueIO
            from shown in IO.lift(held.FoldM(rows, (values, commit) => values.TraverseM(row => apply(row, commit)).As()).As())
            select shown;
        IO<Unit> accept = pending.ValueIO.Bind(held => held.FoldM(unit, (_, commit) =>
            (write(commit) >> pending.SwapIO(static rest => rest.Tail).Map(static _ => unit)).Uninterrupted));
        return (
            Serial(gate, preview),
            Source.merge(changed, drafted.Source),
            commit => Serial(gate,
                from shown in preview
                from admitted in IO.lift(shown.FoldM(unit, (_, row) => apply(row, commit).Map(static _ => unit)).As())
                let saved = restrict(shown, commit)
                from queued in pending.SwapIO(held => held.Add(saved))
                from posted in drafted.Post(unit)
                select unit),
            new Settlement(
                Serial(gate, accept >> settlement.Accept),
                Serial(gate, pending.SwapIO(static _ => Seq<TCommit>()).Bind(_ => drafted.Post(unit)) >> settlement.Discard)));
    }

    public static StateSource<T> Revertible<T>(StateSource<T> source) where T : notnull
        => source.Sources.IsEmpty ? source.Keyed.Match(
            Some: boundary => {
                (IO<Seq<Target<T>>> Read, Func<KeyedCommit<T>, IO<Unit>> Write, Settlement Settlement) recorded = Revertible(boundary.Read, boundary.Write, source.Settlement, (first, now) =>
                    Restored(first, now, boundary.Write));
                return source with {
                    Read = recorded.Read.Map(static targets => targets.Map(static target => target.Value).Strict()),
                    Write = commit => recorded.Write(Keyed(commit)),
                    Keyed = Some(new TargetBoundary<T>(recorded.Read, recorded.Write) { Atomic = boundary.Atomic }),
                    SyncRelease = false,
                    Settlement = recorded.Settlement,
                    Locked = source.Locked,
                };
            },
            None: () => {
                (IO<Seq<T>> Read, Func<Commit<T>, IO<Unit>> Write, Settlement Settlement) recorded = Revertible(source.Read, source.Write, source.Settlement, (first, now) =>
                    Restored(first, now, source.Write));
                return source with {
                    Write = recorded.Write,
                    Settlement = recorded.Settlement,
                    SyncRelease = false,
                };
            }) : Merged(source.Sources.Map(static part => Revertible(part)).Strict());

    private static (IO<Seq<TRow>> Read, Func<TCommit, IO<Unit>> Write, Settlement Settlement) Revertible<TRow, TCommit>(
        IO<Seq<TRow>> read, Func<TCommit, IO<Unit>> write, Settlement settlement, Func<Seq<TRow>, Seq<TRow>, IO<Unit>> restore)
        where TRow : notnull where TCommit : notnull {
        Channel<object> gate = Gate();
        Atom<Option<Seq<TRow>>> opening = Atom(Option<Seq<TRow>>.None);
        IO<Unit> forgotten = opening.SwapIO(static _ => None).Map(static _ => unit);
        IO<Unit> Remembered(Seq<TRow> first) => opening.SwapIO(held => held || Some(first)).Map(static _ => unit);
        IO<Unit> discard = opening.ValueIO.Bind(held => held.Traverse(first => read.Bind(now => restore(first, now.Strict()))).As()).Bind(_ => forgotten);
        return (
            Serial(gate, read),
            commit => Serial(gate,
                from first in read.Map(static rows => rows.Strict())
                from written in write(commit).Catch(static _ => true, error =>
                    (from changed in read.Map(after => after.Strict() != first).IfFail(static _ => true)
                     from saved in when(changed, Remembered(first)).As()
                     select error).Bind(IO.fail<Unit>).Uninterrupted)
                from saved in Remembered(first).Uninterrupted
                select unit),
            new Settlement(
                Serial(gate, settlement.Accept >> forgotten),
                Serial(gate, discard >> settlement.Discard)));
    }

    private static IO<Unit> Restored<T>(Seq<Target<T>> first, Seq<Target<T>> now, Func<KeyedCommit<T>, IO<Unit>> write) where T : notnull
        => now == first
            ? unitIO
            : from same in IO.lift(Fault.Unless(now.Map(static target => target.Identity).Strict() == first.Map(static target => target.Identity).Strict(),
                  SkiaReason.Missing, (first, now)))
              let originals = toHashMap(first.Map(static target => (target.Identity, target.Value)))
              from restored in write(new KeyedCommit<T>(nameof(Revertible), (id, _) => originals.Find(id).ToFin(Fault.Of(SkiaReason.Missing, id))))
              select unit;

    private static IO<Unit> Restored<T>(Seq<T> first, Seq<T> now, Func<Commit<T>, IO<Unit>> write) where T : notnull
        => now == first
            ? unitIO
            : from same in IO.lift(Fault.Unless(now.Count == first.Count, SkiaReason.Missing, (first.Count, now.Count)))
              let originals = now.Zip(first).ToLookup(static pair => pair.First, static pair => pair.Second)
              from unique in IO.lift(Fault.Unless(originals.All(static values => !values.Distinct().Skip(1).Any()), SkiaReason.Repeated, now))
              from restored in write(new Commit<T>(nameof(Revertible), value => toSeq(originals[value]).Head.ToFin(Fault.Of(SkiaReason.Missing, value))))
              select unit;

    public static StateSource<T> Merged<T>(Seq<StateSource<T>> sources) where T : notnull
        => sources switch {
            [var only] => only,
            _ => MergedMany(sources.Strict()),
        };

    private static StateSource<T> MergedMany<T>(Seq<StateSource<T>> sources) where T : notnull {
        Channel<object> gate = Gate();
        Option<Seq<(Key Prefix, TargetBoundary<T> Boundary)>> keyedParts = sources
            .Map(static (source, index) => source.Keyed.Map(boundary => (Prefix: (Key)new Key.Ordinal((uint)index), Boundary: boundary)))
            .Traverse(static part => part).As().Map(static parts => parts.Strict());

        Option<TargetBoundary<T>> keyed = keyedParts.Map(parts => new TargetBoundary<T>(
            parts.MapM(static part => part.Boundary.Read.Map(targets =>
                targets.Map(target => target with { Identity = target.Identity.Under(part.Prefix) }))).Map(static all => all.Flatten().Strict()),
            commit => Serial(gate,
                from held in parts.MapM(static part => part.Boundary.Read.Map(targets => (part.Prefix, part.Boundary, Targets: targets.Strict())))
                from prepared in IO.lift(held.TraverseM(part => StagedKeyed(part.Boundary, commit.Name, part.Targets,
                    (id, value) => commit.Change(id.Under(part.Prefix), value))).As())
                from written in AppliedTogether(prepared)
                select unit)));

        return new(
            sources.MapM(static source => source.Read).Map(static held => held.Flatten().Strict()),
            Source.merge(sources.Map(static source => source.Changed)),
            commit => keyed.Match(
                Some: boundary => boundary.Write(Keyed(commit)),
                None: () => Serial(gate,
                    from held in sources.MapM(static source => source.Read.Map(targets => (Source: source, Targets: targets.Strict())))
                    from prepared in IO.lift(held.TraverseM(part => Staged(part.Source, commit.Name, part.Targets, commit.Change)).As())
                    from written in AppliedTogether(prepared)
                    select unit))) {
            Sources = sources,
            Keyed = keyed,
            SyncRelease = sources.ForAll(static source => source.SyncRelease),
            Settlement = Monoid.combine(sources.Map(static source => source.Settlement)),
            Locked = sources.MapM(static source => source.Locked).Map(static held => held.Fold(LanguageExt.HashSet<Key>.Empty, static (all, next) => all.Union(next))),
        };
    }

    // --- [JOINS]

    public static StateSource<TState> Join<T1, T2, TState>(StateSource<T1> first, StateSource<T2> second, Func<T1, T2, TState> combine, Func<TState, (T1, T2)> split)
        where T1 : notnull where T2 : notnull where TState : notnull {
        Channel<object> gate = Gate();
        Option<TargetBoundary<TState>> keyed =
            from one in first.Keyed
            from two in second.Keyed
            select new TargetBoundary<TState>(
                from ones in one.Read
                from twos in two.Read
                select ones.Bind(left => twos.Map(right => new Target<TState>(Key.Composed(left.Identity, right.Identity), combine(left.Value, right.Value)))).Strict(),
                commit => Serial(gate,
                    from ones in one.Read
                    from twos in two.Read
                    from written in Joined(ones, twos, static left => left.Identity, static right => right.Identity,
                        (left, right) => commit.Change(Key.Composed(left.Identity, right.Identity), combine(left.Value, right.Value)).Map(split),
                        lefts => StagedKeyed(one, commit.Name, ones, (id, left) => Agreed(left, lefts[id])),
                        rights => StagedKeyed(two, commit.Name, twos, (id, right) => Agreed(right, rights[id])))
                    select written));

        return new(
            from ones in first.Read
            from twos in second.Read
            select ones.Bind(one => twos.Map(two => combine(one, two))).Strict(),
            Source.merge(first.Changed, second.Changed),
            commit => keyed.Match(
                Some: boundary => boundary.Write(Keyed(commit)),
                None: () => Serial(gate,
                    from ones in first.Read
                    from twos in second.Read
                    from written in Joined(ones, twos, static left => left, static right => right,
                        (left, right) => commit.Change(combine(left, right)).Map(split),
                        lefts => Staged(first, commit.Name, ones, left => Agreed(left, lefts[left])),
                        rights => Staged(second, commit.Name, twos, right => Agreed(right, rights[right])))
                    select written))) {
            Keyed = keyed,
            SyncRelease = first.SyncRelease && second.SyncRelease,
            Settlement = first.Settlement.Combine(second.Settlement),
            Locked = from left in first.Locked from right in second.Locked select left.Union(right),
        };
    }

    private static IO<Unit> Joined<TLeft, TRight, TLeftKey, TRightKey, TLeftValue, TRightValue>(
        Seq<TLeft> left, Seq<TRight> right, Func<TLeft, TLeftKey> leftKey, Func<TRight, TRightKey> rightKey,
        Func<TLeft, TRight, Fin<(TLeftValue, TRightValue)>> write,
        Func<ILookup<TLeftKey, TLeftValue>, Fin<Prepared>> stageLeft, Func<ILookup<TRightKey, TRightValue>, Fin<Prepared>> stageRight)
        => IO.lift(left.Bind(one => right.Map(two => (one, two)))
                .TraverseM(pair => write(pair.one, pair.two).Map(next => (Left: leftKey(pair.one), Right: rightKey(pair.two), Next: next))).As()
                .Bind(projected => (
                    stageLeft(projected.ToLookup(static row => row.Left, static row => row.Next.Item1)),
                    stageRight(projected.ToLookup(static row => row.Right, static row => row.Next.Item2)))
                    .Apply(static (one, two) => Seq(one, two)).As()))
            .Bind(AppliedTogether);

    public static StateSource<TState> Join<T, TRead, TState>(StateSource<T> source, StateReading<TRead> reading, Func<T, TRead, TState> combine, Func<TState, T> split)
        where T : notnull where TRead : notnull where TState : notnull {
        Option<TargetBoundary<TState>> keyed = source.Keyed.Map(boundary => new TargetBoundary<TState>(
            from ones in boundary.Read
            from read in reading.Read
            select ones.Map(one => new Target<TState>(one.Identity, combine(one.Value, read))).Strict(),
            commit =>
                from ones in boundary.Read
                from read in reading.Read
                from staged in IO.lift(StagedKeyed(boundary, commit.Name, ones.Strict(), (id, one) => commit.Change(id, combine(one, read)).Map(split)))
                from written in AppliedTogether([staged])
                select unit) { Atomic = boundary.Atomic });

        return new(
            from ones in source.Read
            from read in reading.Read
            select ones.Map(one => combine(one, read)),
            Source.merge(source.Changed, reading.Changed),
            commit =>
                from ones in source.Read
                from read in reading.Read
                from staged in IO.lift(Staged(source, commit.Name, ones, one => commit.Change(combine(one, read)).Map(split)))
                from written in AppliedTogether([staged])
                select unit) {
            Keyed = keyed,
            Atomic = source.Atomic,
            SyncRelease = source.SyncRelease,
            Settlement = source.Settlement,
            Locked = source.Locked,
        };
    }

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

    private sealed record Prepared(IO<Unit> Write, IO<Unit> Revert, bool Atomic);

    private static Fin<Prepared> Staged<T>(StateSource<T> part, string name, Seq<T> held, Func<T, Fin<T>> change) where T : notnull
        => held.TraverseM(change).As().Map(next => next == held
            ? new Prepared(unitIO, unitIO, Atomic: true)
            : new Prepared(
                part.Write(new Commit<T>(name, Replaced(held, next))),
                part.Write(new Commit<T>(name, Replaced(next, held))),
                part.Atomic));

    private static Func<T, Fin<T>> Replaced<T>(Seq<T> prior, Seq<T> next) where T : notnull {
        ILookup<T, T> replacements = prior.Zip(next).ToLookup(static pair => pair.First, static pair => pair.Second);
        return value => Agreed(value, replacements[value]);
    }

    private static Fin<Prepared> StagedKeyed<T>(TargetBoundary<T> part, string name, Seq<Target<T>> held, Func<Key, T, Fin<T>> change) where T : notnull
        => from unique in Fault.Unless(toHashSet(held.Map(static target => target.Identity)).Count == held.Count, SkiaReason.Repeated, held)
           from next in held.TraverseM(target => change(target.Identity, target.Value).Map(value => (target.Identity, Before: target.Value, After: value))).As()
           let modified = next.Filter(static row => !EqDefault<T>.Equals(row.Before, row.After)).Strict()
           let replacements = toHashMap(modified.Map(static row => (row.Identity, (row.Before, row.After))))
           select modified.IsEmpty
               ? new Prepared(unitIO, unitIO, Atomic: true)
               : new Prepared(
                   part.Write(new KeyedCommit<T>(name, (id, value) => replacements.Find(id).Match(
                       Some: sides => Replaced(id, value, sides.Before, sides.After, reverting: false),
                       None: () => value))),
                   part.Write(new KeyedCommit<T>(name, (id, value) => replacements.Find(id).Match(
                       Some: sides => Replaced(id, value, sides.After, sides.Before, reverting: true),
                       None: () => value))),
                   part.Atomic);

    private static Fin<T> Replaced<T>(Key identity, T value, T expected, T replacement, bool reverting) where T : notnull
        => (EqDefault<T>.Equals(value, expected), EqDefault<T>.Equals(value, replacement)) switch {
            (true, _) or (false, true) when reverting => replacement,
            (true, _) => replacement,
            _ => Fault.Of(SkiaReason.Order, (identity, expected, value)),
        };

    private static IO<Unit> AppliedTogether(Seq<Prepared> prepared)
        => prepared.FoldBack(unitIO, static (remaining, edit) =>
            (edit.Atomic ? edit.Write : edit.Write.Catch(static _ => true, error => Reverted(edit.Revert, error)))
                .Bind(_ => remaining.Catch(static _ => true, error => Reverted(edit.Revert, error)))).Uninterrupted;

    private static IO<Unit> Reverted(IO<Unit> revert, Error refusal)
        => revert.MapFail(error => refusal + error).Bind(_ => IO.fail<Unit>(refusal));

    private static Fin<T> Agreed<T>(T held, System.Collections.Generic.IEnumerable<T> projected) where T : notnull
        => toSeq(projected.Distinct().Take(2)).Strict() switch {
            [] => held,
            [var only] => only,
            var many => Fault.Of(SkiaReason.Unfit, (held, many)),
        };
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
