using System.Collections.Generic;
using Microsoft.VisualStudio.Threading;
using Rasm.Editing;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ReadModel<TState>(HostEvent<uint> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    public HostEvent<uint> Marks { get; } = marks;

    public Func<RhinoDoc, IO<TState>> Read { get; } = doc => IO.lift(() => read(doc)).Flatten();

    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public Func<RhinoDoc, HostEvent<Func<TState, IO<TState>>>> Updates { get; init; } = static _ => HostEvent.Empty<Func<TState, IO<TState>>>();

    public int MaxRefreshAttempts { get; init; } = 8;

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from key in Key
            from live in IO.lift(() => doc.RuntimeData.GetValue(key, static _ => new LiveModel<TState>()))
            from shown in live.Show(doc, this, () => ignore(doc.RuntimeData.Remove(key)))
            select live).OnMainThread;

    public HostEvent<(TState Before, TState After)> Changed(RhinoDoc doc) => new(Marks.Label, deliver => Scopes.Attached(In(doc).Bind(live => live.Changed.Subscribe(deliver))));

    public StateReading<TState> State(RhinoDoc doc)
        => new(
            Key.Bind(key => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(key))))
                .Bind(live => live.Fold(Read(doc), static (read, model) => model.ReadCurrent(read)))
                .OnMainThread,
            Changed(doc).Signal().Feed);

    private IO<object> Key => Session.Owner.Map<object>(owner => (this, owner));
}

public sealed class LiveModel<TState> where TState : notnull {
    private sealed record Reading(Option<TState> Current, Option<(TState Before, TState After)> Change, Option<Seq<Func<TState, IO<TState>>>> Patches) {
        internal bool Stale => !Patches.Exists(static patches => patches.IsEmpty);

        internal IO<TState> Read(IO<TState> read)
            => (from state in Current
                from patches in Patches
                select patches.FoldM(state, static (prior, patch) => patch(prior))).IfNone(read);
    }

    private sealed record Watch(EnvIO Scope, AsyncSemaphore Gate, int Readers = 1);

    private readonly Atom<Reading> _reading = Atom(new Reading(None, None, None));
    private readonly Ref<Option<Watch>> _watch = Ref(Option<Watch>.None);

    internal LiveModel() { }

    public Option<TState> Value => _reading.Value.Current;

    public HostEvent<(TState Before, TState After)> Changed => HostEvent.Of(_reading).Choose(static reading => reading.Change);

    internal IO<TState> ReadCurrent(IO<TState> read) => _reading.ValueIO.Bind(state => state.Read(read));

    internal IO<Unit> Show(RhinoDoc doc, ReadModel<TState> model, Action evict) {
        IO<TState> read = model.Read(doc).OnMainThread;
        return Scopes.Attached(Scopes.Acquired(
            Join(None).Bind(held => held.Match(
                Some: static active => IO.pure(active.Gate),
                None: () => Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), Observe))).OnMainThread,
            _ => _watch.Exchange(static held => held.Filter(static active => active.Readers > 1).Map(static active => active with { Readers = active.Readers - 1 }))
                .Bind(prior => prior.Filter(static active => active.Readers is 1).Traverse(active =>
                    _reading.SwapIO(static reading => reading with { Change = None, Patches = None }).Map(unit)
                        >> IO.lift(evict).Ensuring(IO.lift(active.Scope.Dispose))).As().Map(unit)).OnMainThread)
            .Bind(gate => EnsureFresh(read, gate, model.MaxRefreshAttempts)));

        IO<Option<Watch>> Join(Option<Watch> first)
            => _watch.Exchange(held => held.Map(static active => active with { Readers = active.Readers + 1 }) || first);

        IO<AsyncSemaphore> Observe(EnvIO scope) {
            uint serial = doc.RuntimeSerialNumber;
            HostEvent<Unit> marks = model.Marks.Choose(id => Conversions.Present(id == serial, unit)) + model.AllDocuments;
            HostEvent<Unit> invalidated = marks.Choose(_ => Some(ignore(_reading.Swap(static held => held with { Patches = None, Change = None }))))
                + model.Updates(doc).Choose(patch => Some(ignore(_reading.Swap(held => held with { Patches = held.Patches.Map(rows => rows.Add(patch)), Change = None }))));
            return (from gate in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
                    from subscribed in invalidated.Signal(perTurn: true)
                        .Within(_ => when(IO.lift(() => doc.IsLive && gate.CurrentCount > 0), EnsureFresh(read, gate, model.MaxRefreshAttempts)).As().OnMainThread)
                    select gate).Scoped(Some(scope))
                .Bind(gate => Join(Some(new Watch(scope, gate))).Bind(prior => prior.Match(
                    Some: active => IO.lift(scope.Dispose).Map(_ => active.Gate),
                    None: () => IO.pure(gate))));
        }
    }

    private IO<Unit> EnsureFresh(IO<TState> read, AsyncSemaphore gate, int attempts)
        => Scopes.Acquired(IO.liftAsync(environment => gate.EnterAsync(environment.Token))).Bind(_ =>
            Monad.recur(attempts, remaining => (_reading.Value, _watch.Value.IsNone, remaining) switch {
                ( { Stale: false }, _, _) or (_, true, _) => IO.pure(Next.Done<int, Unit>(unit)),
                (_, _, <= 0) => IO.fail<Next<int, Unit>>(Fault.Of(RhinoReason.Busy, typeof(ReadModel<TState>))),
                (var held, _, _) => held.Read(read).Bind(next => _reading.SwapMaybeIO(current =>
                    ReferenceEquals(current, held)
                        ? Some(current with {
                            Current = Some(next),
                            Change = current.Current.Filter(prior => !EqualityComparer<TState>.Default.Equals(prior, next)).Map(prior => (prior, next)),
                            Patches = Some(Seq<Func<TState, IO<TState>>>()),
                        })
                        : None)).Map(_ => Next.Loop<int, Unit>(remaining - 1)),
            }).As()).Bracket().OnMainThread;
}
