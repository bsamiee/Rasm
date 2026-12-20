using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

public sealed class ReadModel<TState>(HostEvent<uint> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    public HostEvent<uint> Marks { get; } = marks;

    public Func<RhinoDoc, IO<TState>> Read { get; } = read;

    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public Func<RhinoDoc, HostEvent<Func<TState, IO<TState>>>> Updates { get; init; } = static _ => HostEvent.Empty<Func<TState, IO<TState>>>();

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from live in IO.lift(() => doc.RuntimeData.GetValue(this, static _ => new LiveModel<TState>()))
            let serial = doc.RuntimeSerialNumber
            let triggers = Marks.Choose(id => Conversions.Present(id == serial, unit)) + AllDocuments
            from shown in live.Show(
                IO.lift(() => Read(doc)).Flatten().OnMainThread,
                triggers,
                Updates(doc),
                () => ignore(doc.RuntimeData.Remove(this)))
            select live).OnMainThread;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc) => new(Marks.Label, deliver => Scopes.Attached(In(doc).Bind(live => live.Changed.Subscribe(deliver))));

    public StateReading<TState> State(RhinoDoc doc)
        => new(
            IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(this)))
                .Bind(live => live.Fold(IO.lift(() => Read(doc)).Flatten(), static (read, model) => model.ReadCurrent(read)))
                .OnMainThread,
            Changed(doc).Signal().Feed);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private const int MaxRefreshAttempts = 8;

    private sealed record Reading(Option<TState> Current, Option<Transition<TState>> Change, Option<Seq<Func<TState, IO<TState>>>> Patches) {
        internal bool Stale => !Patches.Exists(static patches => patches.IsEmpty);

        internal IO<TState> Read(IO<TState> read)
            => (from state in Current
                from patches in Patches
                select patches.FoldM(state, static (prior, patch) => patch(prior))).IfNone(read);
    }

    private sealed record Watch(int Readers, Option<(EnvIO Scope, AsyncSemaphore Gate)> Active);

    private readonly Atom<Reading> _reading = Atom(new Reading(None, None, None));
    private readonly Atom<Watch> _watch = Atom(new Watch(0, None));

    internal LiveModel() { }

    public Option<TState> Value => _reading.Value.Current;

    public HostEvent<Transition<TState>> Changed => HostEvent.Of(_reading).Choose(static reading => reading.Change);

    internal IO<TState> ReadCurrent(IO<TState> read) => _reading.ValueIO.Bind(state => state.Read(read));

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read, HostEvent<Unit> marks, HostEvent<Func<TState, IO<TState>>> updates, Action evict) {
        return Scopes.Attached(Scopes.Acquired(
                IO.lift(() => _watch.Value.Active).Bind(active => active.Map(IO.pure).IfNone(() =>
                    Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), Observe)))
                    .Bind(active => _watch.SwapIO(held => new Watch(held.Readers + 1, Some(active)))).OnMainThread,
                reader => _watch.SwapIO(static held => held.Readers is 1 ? new Watch(0, None) : new Watch(held.Readers - 1, held.Active))
                    .Bind(held => when(held.Readers is 0,
                        _reading.SwapIO(static reading => reading with { Change = None, Patches = None }).Map(unit)
                            >> IO.lift(() => {
                                evict();
                                reader.Active.Iter(static active => active.Scope.Dispose());
                            })).As()).OnMainThread)
            .Bind(watch => watch.Active.Match(
                Some: active => EnsureFresh(read, active.Gate),
                None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, typeof(ReadModel<TState>))))));

        IO<(EnvIO Scope, AsyncSemaphore Gate)> Observe(EnvIO scope) {
            HostEvent<Unit> invalidated = marks.Choose(_ => Some(_reading.Swap(static held => held with { Patches = None, Change = None })).Map(unit))
                + updates.Choose(patch => Some(_reading.Swap(held => held with { Patches = held.Patches.Map(rows => rows.Add(patch)), Change = None })).Map(unit));
            return (from gate in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
                    from subscribed in invalidated.PerTurn().Within(_ => IO.lift(() => gate.CurrentCount > 0)
                        .Bind(available => available ? EnsureFresh(read, gate) : unitIO).OnMainThread)
                    select (Scope: scope, Gate: gate)).Scoped(Some(scope));
        }
    }

    private IO<Unit> EnsureFresh(IO<TState> read, AsyncSemaphore gate)
        => Scopes.Acquired(IO.liftAsync(environment => gate.EnterAsync(environment.Token))).Bind(_ =>
            Monad.recur(MaxRefreshAttempts, remaining => (_reading.Value.Stale, _watch.Value.Readers, remaining) switch {
                (false, _, _) or (_, 0, _) => IO.pure(Next.Done<int, Unit>(unit)),
                (_, _, 0) => IO.fail<Next<int, Unit>>(Fault.Of(RhinoReason.Busy, typeof(ReadModel<TState>))),
                _ => RefreshCore(read).Map(_ => Next.Loop<int, Unit>(remaining - 1)),
            }).As()).Bracket().OnMainThread;

    private IO<Unit> RefreshCore(IO<TState> read)
        => _reading.ValueIO.Bind(held => when(held.Stale, held.Read(read).Bind(next => _reading.SwapMaybeIO(current =>
            ReferenceEquals(current, held)
                ? Some(current with {
                    Current = Some(next),
                    Change = current.Current.Filter(prior => !EqualityComparer<TState>.Default.Equals(prior, next)).Map(prior => new Transition<TState>(prior, next)),
                    Patches = Some(Seq<Func<TState, IO<TState>>>()),
                })
                : None).Map(unit))).As());
}
