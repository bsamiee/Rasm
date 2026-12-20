using System.Globalization;
using System.Threading.Channels;
using LanguageExt.ClassInstances;
using Rasm.Traversals;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;

namespace Rasm.Presentation.Editing;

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
    internal Option<HashSet<Key>> Selection { get; init; }
    internal HashSet<Key> Fields { get; init; }

    public Fin<T> From(Option<T> current) => (current || Value).ToFin(Fault.Of(PresentationReason.Missing, typeof(T))).Bind(Change);

    public Edit<TOuter> In<TOuter>(Func<TOuter, Option<T>> read, Func<TOuter, T, Fin<TOuter>> write) where TOuter : notnull
        => new(Phase, outer => From(read(outer)).Bind(next => write(outer, next))) {
            Border = Border.Map<Func<TOuter, Fin<TOuter>>>(border =>
                outer => (this with { Change = border }).From(read(outer)).Bind(next => write(outer, next))),
        };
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

public static class Edit {
    public static Edit<T> To<T>(EditPhase phase, T value) where T : notnull => new(phase, _ => value) { Value = value };
}

public static class Store {
    public static IO<Store<T>> Open<T>(StateSource<T> source, QuantityFormat format) where T : notnull => Store<T>.Opened(source, format);

    public static IO<Store<T>> Scoped<T>(StateSource<T> source, QuantityFormat format) where T : notnull
        => use(Store<T>.Opened(source, format), static store => store.Close());
}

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
            Some: boundary => DeferredKeyed(source, boundary),
            None: () => DeferredUnkeyed(source));

    private static StateSource<T> DeferredKeyed<T>(StateSource<T> source, TargetBoundary<T> boundary) where T : notnull {
        Atom<Seq<KeyedCommit<T>>> pending = Atom(Seq<KeyedCommit<T>>());
        Conduit<Unit, Unit> drafted = Conduit.make(Buffer<Unit>.Newest(1));
        Channel<object> gate = Gate();

        IO<Seq<Target<T>>> readKeyed =
            from targets in boundary.Read
            from held in pending.ValueIO
            from shown in IO.lift(held.FoldM(targets, static (values, commit) =>
                values.TraverseM(target => commit.Change(target.Identity, target.Value).Map(next => target with { Value = next })).As()).As())
            select shown.Strict();

        IO<Unit> accept = pending.ValueIO.Bind(held => held.FoldM(unit, (_, commit) =>
            (boundary.Write(commit) >> pending.SwapIO(static rest => rest.Tail).Map(static _ => unit)).Uninterrupted));

        Func<KeyedCommit<T>, IO<Unit>> writeKeyed = commit => Serial(gate,
            from shown in readKeyed
            from admitted in IO.lift(shown.FoldM(unit, (_, target) => commit.Change(target.Identity, target.Value).Map(static _ => unit)).As())
            let targets = toHashSet(shown.Map(static target => target.Identity))
            from queued in pending.SwapIO(held => held.Add(commit with {
                Change = (id, value) => targets.Contains(id) ? commit.Change(id, value) : value,
            }))
            from posted in drafted.Post(unit)
            select unit);

        return new(
            Serial(gate, readKeyed.Map(static targets => targets.Map(static target => target.Value).Strict())),
            Source.merge(source.Changed, drafted.Source),
            commit => writeKeyed(Keyed(commit))) {
            Keyed = Some(new TargetBoundary<T>(Serial(gate, readKeyed), writeKeyed) { Atomic = boundary.Atomic }),
            Atomic = boundary.Atomic,
            SyncRelease = source.SyncRelease,
            Settlement = new Settlement(
                Serial(gate, accept >> source.Settlement.Accept),
                Serial(gate, pending.SwapIO(static _ => Seq<KeyedCommit<T>>()).Bind(_ => drafted.Post(unit)) >> source.Settlement.Discard)),
            Locked = source.Locked,
        };
    }

    private static StateSource<T> DeferredUnkeyed<T>(StateSource<T> source) where T : notnull {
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
            Atomic = source.Atomic,
            SyncRelease = source.SyncRelease,
            Settlement = new Settlement(
                Serial(gate, accept >> source.Settlement.Accept),
                Serial(gate, pending.SwapIO(static _ => Seq<Commit<T>>()).Bind(_ => drafted.Post(unit)) >> source.Settlement.Discard)),
            Locked = source.Locked,
        };
    }

    public static StateSource<T> Revertible<T>(StateSource<T> source) where T : notnull
        => source.Sources.IsEmpty ? Recorded(source) : Merged(source.Sources.Map(static part => Revertible(part)).Strict());

    private static StateSource<T> Recorded<T>(StateSource<T> source) where T : notnull
        => source.Keyed.Match(
            Some: boundary => RecordedKeyed(source, boundary),
            None: () => RecordedUnkeyed(source));

    private static StateSource<T> RecordedKeyed<T>(StateSource<T> source, TargetBoundary<T> boundary) where T : notnull {
        Channel<object> gate = Gate();
        Atom<Option<Seq<Target<T>>>> opening = Atom(Option<Seq<Target<T>>>.None);
        IO<Unit> forgotten = opening.SwapIO(static _ => None).Map(static _ => unit);

        IO<Unit> discard = opening.ValueIO.Bind(held => held.Traverse(first =>
            from now in boundary.Read
            let expectedIds = first.Map(static target => target.Identity).Strict()
            let currentIds = now.Map(static target => target.Identity).Strict()
            from same in IO.lift(Fault.Unless(currentIds == expectedIds, PresentationReason.Missing, (expectedIds, currentIds)))
            let originals = toHashMap(first.Map(static target => (target.Identity, target.Value)))
            from written in now.Strict() == first
                ? unitIO
                : boundary.Write(new KeyedCommit<T>(nameof(Revertible), (id, _) => originals.Find(id).ToFin(Fault.Of(PresentationReason.Missing, id))))
            select unit).As()).Bind(_ => forgotten);

        Func<KeyedCommit<T>, IO<Unit>> writeKeyed = commit => Serial(gate,
            from first in boundary.Read
            let captured = first.Strict()
            from written in boundary.Write(commit).Catch(static _ => true, error =>
                (from after in boundary.Read.IfFail(_ => captured)
                 from saved in after.Strict() != captured ? opening.SwapIO(held => held || Some(captured)).Map(static _ => unit) : unitIO
                 from failed in IO.fail<Unit>(error)
                 select unit).Uninterrupted)
            from saved in opening.SwapIO(held => held || Some(captured)).Uninterrupted
            select unit);

        return source with {
            Read = Serial(gate, source.Read),
            Write = commit => writeKeyed(Keyed(commit)),
            Keyed = Some(new TargetBoundary<T>(Serial(gate, boundary.Read), writeKeyed) { Atomic = boundary.Atomic }),
            SyncRelease = false,
            Settlement = new Settlement(
                Serial(gate, source.Settlement.Accept >> forgotten),
                Serial(gate, discard >> source.Settlement.Discard)),
        };
    }

    private static StateSource<T> RecordedUnkeyed<T>(StateSource<T> source) where T : notnull {
        Channel<object> gate = Gate();
        Atom<Option<Seq<T>>> opening = Atom(Option<Seq<T>>.None);
        IO<Unit> forgotten = opening.SwapIO(static _ => None).Map(static _ => unit);
        IO<Unit> discard = opening.ValueIO.Bind(held => held.Traverse(first =>
            from now in source.Read
            let current = now.Strict()
            from same in IO.lift(Fault.Unless(current.Count == first.Count, PresentationReason.Missing, (first.Count, current.Count)))
            from written in current == first
                ? unitIO
                : from unique in IO.lift(Fault.Unless(
                      current.Zip(first).ToLookup(static pair => pair.First, static pair => pair.Second).All(static values => !values.Distinct().Skip(1).Any()),
                      PresentationReason.Repeated, current))
                  let originals = current.Zip(first).ToLookup(static pair => pair.First, static pair => pair.Second)
                  from reverted in source.Write(new Commit<T>(nameof(Revertible), value =>
                      toSeq(originals[value]).Head.ToFin(Fault.Of(PresentationReason.Missing, value))))
                  select unit
            select unit).As()).Bind(_ => forgotten);
        return source with {
            SyncRelease = false,
            Settlement = new Settlement(
                Serial(gate, source.Settlement.Accept >> forgotten),
                Serial(gate, discard >> source.Settlement.Discard)),
            Write = commit => Serial(gate,
                from first in source.Read
                let captured = first.Strict()
                from written in source.Write(commit).Catch(static _ => true, error =>
                    (from after in source.Read.IfFail(_ => captured)
                     from saved in after.Strict() != captured ? opening.SwapIO(held => held || Some(captured)).Map(static _ => unit) : unitIO
                     from failed in IO.fail<Unit>(error)
                     select unit).Uninterrupted)
                from saved in opening.SwapIO(held => held || Some(captured)).Uninterrupted
                select unit),
        };
    }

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
                select ones.Bind(left => twos.Map(right => new Target<TState>(Paired(left.Identity, right.Identity), combine(left.Value, right.Value)))).Strict(),
                commit => Serial(gate,
                    from ones in one.Read
                    from twos in two.Read
                    let pairs = ones.Bind(left => twos.Map(right => (Left: left, Right: right)))
                    from projected in IO.lift(pairs.TraverseM(pair => commit.Change(Paired(pair.Left.Identity, pair.Right.Identity), combine(pair.Left.Value, pair.Right.Value))
                        .Map(next => (Left: pair.Left.Identity, Right: pair.Right.Identity, Next: split(next)))).As())
                    let lefts = projected.ToLookup(static row => row.Left, static row => row.Next.Item1)
                    let rights = projected.ToLookup(static row => row.Right, static row => row.Next.Item2)
                    from prepared in IO.lift((
                        StagedKeyed(one, commit.Name, ones, (id, left) => Agreed(left, lefts[id])),
                        StagedKeyed(two, commit.Name, twos, (id, right) => Agreed(right, rights[id])))
                        .Apply(static (left, right) => Seq(left, right)).As())
                    from written in AppliedTogether(prepared)
                    select unit));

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
                    let pairs = ones.Bind(left => twos.Map(right => (Left: left, Right: right)))
                    from projected in IO.lift(pairs.TraverseM(pair => commit.Change(combine(pair.Left, pair.Right))
                        .Map(next => (pair.Left, pair.Right, Next: split(next)))).As())
                    let lefts = projected.ToLookup(static row => row.Left, static row => row.Next.Item1)
                    let rights = projected.ToLookup(static row => row.Right, static row => row.Next.Item2)
                    from prepared in IO.lift((
                        Staged(first, commit.Name, ones, left => Agreed(left, lefts[left])),
                        Staged(second, commit.Name, twos, right => Agreed(right, rights[right])))
                        .Apply(static (left, right) => Seq(left, right)).As())
                    from written in AppliedTogether(prepared)
                    select unit))) {
            Keyed = keyed,
            SyncRelease = first.SyncRelease && second.SyncRelease,
            Settlement = first.Settlement.Combine(second.Settlement),
            Locked = from left in first.Locked from right in second.Locked select left.Union(right),
        };
    }

    private static Key.Path Paired(Key left, Key right)
        => new([new Key.Named(left.Identifier), new Key.Named(right.Identifier)]);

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
        => from unique in Fault.Unless(toHashSet(held.Map(static target => target.Identity)).Count == held.Count, PresentationReason.Repeated, held)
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
            _ => Fault.Of(PresentationReason.Order, (identity, expected, value)),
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
            var many => Fault.Of(PresentationReason.Unfit, (held, many)),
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

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private readonly StateSource<T> _source;
    private readonly QuantityFormat _format;
    private readonly Atom<Held> _held;
    private IO<Unit>? _cancelFollowing;
    private readonly AsyncLocal<Atom<Seq<(Property<T> Property, Edit<T> Edit)>>?> _batch = new();
    private readonly Channel<object> _edits = StateSource.Gate();
    private readonly Lock _changeGate = new();
    private Option<(Option<Snapshot<T>> Latest, HashSet<Channel<Snapshot<T>>> Subscribers)> _changes =
        Some((Option<Snapshot<T>>.None, HashSet<Channel<Snapshot<T>>>()));

    private Store(StateSource<T> source, QuantityFormat format, Held held) => (_source, _format, _held) = (source, format, Atom(held));

    public IO<Snapshot<T>> Now => _held.ValueIO.Bind(Shown);

    public IO<Unit> Refresh() => StateSource.Serial(_edits, Followed);

    public Source<Snapshot<T>> Changed
        => new(SourceT.liftIO<IO, Channel<Snapshot<T>>>(use(Subscribed, Unsubscribed))
            .Bind(static channel => SourceT.lift<IO, Snapshot<T>>(channel)));

    // --- [LIFETIME]

    internal static IO<Store<T>> Opened(StateSource<T> source, QuantityFormat format)
        => from targets in Read(source)
           let store = new Store<T>(source, format, new Held(targets.Values, targets.Selection))
           from seeded in store.Now.Bind(store.Published)
           from following in source.Changed.ReduceIO(unit, (_, _) => store.Refresh().Map(static done => Reduced.Continue(done))).Fork()
           from registered in IO.lift(() => Volatile.Write(ref store._cancelFollowing, following.Cancel))
           select store;

    public IO<Unit> Flush() => StateSource.Serial(_edits,
        from held in _held.SwapIO(Ended)
        from flushed in (held.Writes.IterM(Written) >> when(!held.Writes.IsEmpty, Followed).As()).Uninterrupted
        select unit);

    public IO<Unit> Close()
        => (StopFollowing >> StateSource.Serial(_edits, CloseWrites)).Ensuring(IO.lift(Completed)).Uninterrupted;

    public void Dispose()
        => ignore((_source.SyncRelease && _edits.Reader.TryRead(out object? token)
            ? (StopFollowing >> CloseWrites).Ensuring(IO.lift(() => ignore(_edits.Writer.TryWrite(token))))
            : _held.SwapIO(static held => held with { Closed = true, Draft = None, Writes = [] }).Bind(_ => StopFollowing))
            .Ensuring(IO.lift(Completed)).RunSafe());

    private IO<Unit> StopFollowing
        => IO.lift(() => Interlocked.Exchange(ref _cancelFollowing, value: null) ?? unitIO).Flatten();

    private IO<Unit> CloseWrites
        => _held.SwapIO(held => held.Closed ? held with { Writes = [] } : Ended(held) with { Closed = true })
            .Bind(held => held.Writes.IterM(Written));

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
        => IO.liftVAsync(env => CollectedAsync(edits, env)).Bind(Together);

    public IO<Unit> Together(Seq<(Property<T> Property, Edit<T> Edit)> edits)
        => edits.Last.Map(last =>
            from samePhase in IO.lift(Fault.Unless(edits.ForAll(row => row.Edit.Phase == last.Edit.Phase), PresentationReason.Order, last.Property.Key))
            from sameTargets in IO.lift(Fault.Unless(edits.ForAll(row => row.Edit.Selection == last.Edit.Selection), PresentationReason.Order, last.Property.Key))
            from edited in Edited(last.Property, new Edit<T>(last.Edit.Phase,
                value => edits.FoldM(value, static (held, row) => row.Edit.Change(held)).As()) {
                Border = edits.Exists(static row => row.Edit.Border.IsSome)
                    ? Some<Func<T, Fin<T>>>(value => edits.FoldM(value, static (held, row) => row.Edit.Border.IfNone(row.Edit.Change)(held)).As())
                    : None,
                Selection = last.Edit.Selection,
                Fields = edits.Fold(LanguageExt.HashSet<Key>.Empty, static (fields, row) => fields.Union(row.Edit.Fields).TryAdd(row.Property.Key)),
            })
            select unit).IfNone(unitIO);

    private async ValueTask<Seq<(Property<T> Property, Edit<T> Edit)>> CollectedAsync(IO<Unit> edits, EnvIO env) {
        Atom<Seq<(Property<T> Property, Edit<T> Edit)>>? outer = _batch.Value;
        Atom<Seq<(Property<T> Property, Edit<T> Edit)>> inner = Atom(Seq<(Property<T> Property, Edit<T> Edit)>());
        _batch.Value = inner;
        try {
            await edits.RunAsync(env).ConfigureAwait(false);
            return inner.Value;
        } finally {
            _batch.Value = outer;
        }
    }

    private IO<Unit> Edited(Property<T> property, Edit<T> edit)
        => IO.lift(() => Optional(_batch.Value)).Bind(batch => batch.Match(
            Some: collected => collected.SwapIO(rows => rows.Add((property, edit))).Map(static _ => unit),
            None: () => StateSource.Serial(_edits, Kept(property, edit))));

    private IO<Unit> Kept(Property<T> property, Edit<T> edit)
        => from scope in Observed(Some(edit.Phase))
           let fields = edit.Fields.TryAdd(property.Key)
           from held in _held.SwapIO(current => current.Closed ? current with { Writes = [] }
               : Apply(scope.Targets.Map(targets => current.Updated(targets.Values, targets.Selection)).IfNone(current), scope.Locked, fields, property, edit))
           from done in held.Closed
               ? unitIO
               : held.Writes.IsEmpty
                   ? Shown(held).Bind(Published)
                   : (held.Writes.IterM(Written) >> Followed).Uninterrupted
           select unit;

    private Held Apply(Held held, HashSet<Key> locked, HashSet<Key> fields, Property<T> property, Edit<T> edit)
        => (edit.Selection.IsSome && edit.Selection != held.Selection, fields.Exists(key => locked.Exists(key.Within))) switch {
            (true, _) => held.Rejected(fields, Fault.Of(PresentationReason.Order, property.Key)),
            (false, true) => held.Rejected(fields, Fault.Of(PresentationReason.Derived, property.Key)),
            (false, false) => Next(held, property, edit, fields),
        };

    private IO<(Option<(Seq<T> Values, Option<HashSet<Key>> Selection)> Targets, HashSet<Key> Locked)> Observed(Option<EditPhase> phase)
        => from open in _held.ValueIO.Map(static held => !held.Closed)
           from targets in open && phase.ForAll(static step => step == EditPhase.Begin || step == EditPhase.Commit)
               ? Read(_source).Map(Some)
               : IO.pure(Option<(Seq<T>, Option<HashSet<Key>>)>.None)
           from locked in open && phase.Exists(static step => step != EditPhase.Cancel) ? _source.Locked : IO.pure(LanguageExt.HashSet<Key>.Empty)
           select (targets, locked);

    private IO<Unit> Written((HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit) write)
        => _source.Keyed.Match(
            Some: boundary => boundary.Write(new KeyedCommit<T>(write.Commit.Name, (key, value) => write.Selection.ForAll(selected => selected.Contains(key))
                ? write.Commit.Change(value)
                : value)),
            None: () => _source.Write(write.Commit))
            .IfFail(error => _held.SwapIO(held => held.Rejected(write.Fields, error)).Map(static _ => unit));

    private static IO<(Seq<T> Values, Option<HashSet<Key>> Selection)> Read(StateSource<T> source)
        => source.Keyed.Match(
            Some: boundary => boundary.Read.Map(static targets => (
                targets.Map(static target => target.Value).Strict(),
                Some(toHashSet(targets.Map(static target => target.Identity))))),
            None: () => source.Read.Map(static values => (values.Strict(), Option<HashSet<Key>>.None)));

    private IO<Unit> Followed
        => Observed(None).Bind(scope => scope.Targets.Map(targets =>
            from held in _held.SwapIO(current => current.Closed ? current : current.Updated(targets.Values, targets.Selection))
            from published in held.Closed ? unitIO : Shown(held).Bind(Published)
            select unit).IfNone(unitIO));

    private IO<Snapshot<T>> Shown(Held held)
        => (held.Closed ? IO.pure(LanguageExt.HashSet<Key>.Empty) : _source.Locked).Map(locked => new Snapshot<T>(held.Draft.Map(static draft => draft.Shown).IfNone(held.Source),
            (property, edit) => Edited(property, edit with { Selection = held.Selection })) {
            Committed = held.Draft.Map(_ => held.Source),
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Property.Key),
            Locked = locked,
            Format = _format,
        });

    // --- [TRANSITIONS]

    private Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(draft => Pending(held.Selection, draft)) };

    private Seq<(HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit)> Pending(Option<HashSet<Key>> selection, Draft draft)
        => draft.Steps.IsEmpty ? [] : [(draft.Fields, selection, Named(draft.Property, draft.Stepped.Head, draft.Accumulated))];

    private Commit<T> Named(Property<T> property, Option<T> first, Func<T, Fin<T>> change)
        => new(first.Map(next => property.Said(next, _format)).IfNone(property.Name), change);

    private Held Next(Held held, Property<T> property, Edit<T> edit, HashSet<Key> fields)
        => (edit.Phase == EditPhase.Cancel, held.Draft.Exists(draft => draft.Fields.Overlaps(fields))) switch {
            (true, true) => held with { Draft = None, Refused = fields.Fold(held.Refused, static (all, key) => all.Remove(key)), Writes = [] },
            (true, false) => held with { Refused = fields.Fold(held.Refused, static (all, key) => all.Remove(key)), Writes = [] },
            (false, true) when edit.Phase != EditPhase.Begin => Applied(held with { Writes = [] }, property, edit, fields),
            (false, _) => Applied(Ended(held), property, edit, fields),
        };

    private Held Applied(Held open, Property<T> property, Edit<T> edit, HashSet<Key> fields) {
        Draft draft = open.Draft.Map(held => held with { Fields = held.Fields.Union(fields) })
            .IfNone(() => new Draft(property, fields, open.Source, open.Source));
        Fin<Seq<T>> moved = draft.Stepped.TraverseM(edit.Change).As().Map(static targets => targets.Strict());
        Held settled = open with {
            Refused = moved.Match(
                Succ: _ => fields.Fold(open.Refused, static (all, key) => all.Remove(key)),
                Fail: error => fields.Fold(open.Refused, (all, key) => all.AddOrUpdate(key, error))),
        };
        return edit.Phase.Switch(
            (Store: this, Property: property, Edit: edit, Held: settled, Draft: draft, Moved: moved.ToOption()),
            begin: static state => state.Held with { Draft = state.Draft.Previewed(state.Edit, state.Moved) },
            preview: static state => state.Held with { Draft = state.Draft.Previewed(state.Edit, state.Moved) },
            step: static state => state.Held with {
                Draft = state.Moved.Map(targets => state.Draft with {
                    Steps = state.Draft.Steps.Add(state.Edit.Change),
                    Preview = None,
                    Shown = targets,
                    Stepped = targets,
                }).IfNone(state.Draft),
            },
            commit: static state => state.Moved.Match(
                Some: targets => state.Held with {
                    Draft = None,
                    Writes = targets == state.Held.Source ? state.Held.Writes : state.Held.Writes.Add((
                        state.Draft.Fields, state.Held.Selection, state.Store.Named(
                            state.Property, targets.Head, value => state.Draft.Accumulated(value).Bind(state.Edit.Change)))),
                },
                None: () => state.Held with { Draft = state.Draft }),
            cancel: static state => state.Held);
    }

    private sealed record Draft(Property<T> Property, HashSet<Key> Fields, Seq<T> Shown, Seq<T> Stepped) {
        internal Seq<Func<T, Fin<T>>> Steps { get; init; }
        internal Option<Func<T, Fin<T>>> Preview { get; init; }

        internal Fin<T> Accumulated(T value) => Steps.FoldM(value, static (held, change) => change(held)).As();

        internal Draft Previewed(Edit<T> edit, Option<Seq<T>> moved)
            => moved.Map(targets => this with { Preview = edit.Change, Shown = targets })
                .IfNone(() => edit.Border.Bind(border => Stepped.TraverseM(border).As().ToOption()
                    .Map(targets => this with { Preview = border, Shown = targets.Strict() })).IfNone(this));

        internal Fin<Draft> Rebased(Seq<T> targets)
            => from stepped in targets.TraverseM(Accumulated).As()
               from shown in Preview.Map(change => stepped.TraverseM(change).As()).IfNone(() => stepped)
               select this with { Stepped = stepped.Strict(), Shown = shown.Strict() };
    }

    private sealed record Held(Seq<T> Source, Option<HashSet<Key>> Selection) {
        internal bool Closed { get; init; }
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit)> Writes { get; init; }

        internal Held Rejected(HashSet<Key> fields, Error error)
            => this with { Refused = fields.Fold(Refused, (all, key) => all.AddOrUpdate(key, error)), Writes = [] };

        internal Held Updated(Seq<T> targets, Option<HashSet<Key>> selection) {
            Held current = this with { Source = targets, Selection = selection, Writes = [] };
            return Draft.Map(draft => (Selection == selection, targets == Source) switch {
                (false, _) => (current with { Draft = None }).Rejected(draft.Fields, Fault.Of(PresentationReason.Order, draft.Property.Key)),
                (true, false) => draft.Rebased(targets).Match(
                    Succ: shown => current with { Draft = shown },
                    Fail: error => (current with { Draft = None }).Rejected(draft.Fields, error)),
                (true, true) => current,
            }).IfNone(current);
        }
    }
}
