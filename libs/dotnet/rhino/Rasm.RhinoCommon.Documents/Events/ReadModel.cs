using System.Collections.Generic;
using System.ComponentModel;
using Microsoft.VisualStudio.Threading;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    A value read from a document, kept while someone holds it and read again once in a turn that marks it. `Updates` changes the value it holds in place of a new reading.
    It is read on the main thread. Work that takes time follows an event with `Delivery.Latest` instead
    """)]
public sealed class ReadModel<TState>(HostEvent<uint> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    public HostEvent<uint> Marks { get; } = marks;

    public Func<RhinoDoc, IO<TState>> Read { get; } = read;

    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public Func<RhinoDoc, HostEvent<Func<TState, IO<TState>>>> Updates { get; init; } = static _ => HostEvent.Empty<Func<TState, IO<TState>>>();

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from key in Key
            from live in IO.lift(() => doc.RuntimeData.GetValue(key, static _ => new LiveModel<TState>()))
            let serial = doc.RuntimeSerialNumber
            from shown in live.Show(
                doc,
                IO.lift(() => Read(doc)).Flatten().OnMainThread,
                Marks.Choose(id => Conversions.Present(id == serial, unit)) + AllDocuments,
                Updates(doc),
                () => ignore(doc.RuntimeData.Remove(key)))
            select live).OnMainThread;

    public HostEvent<(TState Before, TState After)> Changed(RhinoDoc doc) => new(Marks.Label, deliver => Scopes.Attached(In(doc).Bind(live => live.Changed.Subscribe(deliver))));

    public StateReading<TState> State(RhinoDoc doc)
        => new(
            Key.Bind(key => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(key))))
                .Bind(live => live.Fold(IO.lift(() => Read(doc)).Flatten(), static (read, model) => model.ReadCurrent(read)))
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

    private sealed record Watch(int Readers, Option<(EnvIO Scope, AsyncSemaphore Gate)> Active);

    private const int MaxRefreshAttempts = 8;

    private readonly Atom<Reading> _reading = Atom(new Reading(None, None, None));
    private readonly Atom<Watch> _watch = Atom(new Watch(0, None));

    internal LiveModel() { }

    public Option<TState> Value => _reading.Value.Current;

    public HostEvent<(TState Before, TState After)> Changed => HostEvent.Of(_reading).Choose(static reading => reading.Change);

    internal IO<TState> ReadCurrent(IO<TState> read) => _reading.ValueIO.Bind(state => state.Read(read));

    internal IO<Unit> Show(RhinoDoc doc, IO<TState> read, HostEvent<Unit> marks, HostEvent<Func<TState, IO<TState>>> updates, Action evict) {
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
            HostEvent<Unit> invalidated = marks.Choose(_ => Some(ignore(_reading.Swap(static held => held with { Patches = None, Change = None }))))
                + updates.Choose(patch => Some(ignore(_reading.Swap(held => held with { Patches = held.Patches.Map(rows => rows.Add(patch)), Change = None }))));
            return (from gate in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
                    from subscribed in invalidated.PerTurn(unit, static (_, _) => unit)
                        .Within(_ => when(IO.lift(() => doc.IsLive && gate.CurrentCount > 0), EnsureFresh(read, gate)).As().OnMainThread)
                    select (Scope: scope, Gate: gate)).Scoped(Some(scope));
        }
    }

    private IO<Unit> EnsureFresh(IO<TState> read, AsyncSemaphore gate)
        => Scopes.Acquired(IO.liftAsync(environment => gate.EnterAsync(environment.Token))).Bind(_ =>
            Monad.recur(MaxRefreshAttempts, remaining => (_reading.Value, _watch.Value.Readers, remaining) switch {
                ( { Stale: false }, _, _) or (_, 0, _) => IO.pure(Next.Done<int, Unit>(unit)),
                (_, _, 0) => IO.fail<Next<int, Unit>>(Fault.Of(RhinoReason.Busy, typeof(ReadModel<TState>))),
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
