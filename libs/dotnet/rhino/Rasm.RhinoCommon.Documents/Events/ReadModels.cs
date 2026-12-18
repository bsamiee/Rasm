using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

public sealed record ReadModel<TState>(HostEvent<uint> Marks, Func<RhinoDoc, IO<TState>> Read) where TState : notnull {
    private static readonly ConditionalWeakTable<RhinoDoc, ConcurrentDictionary<ReadModel<TState>, LiveModel<TState>>> s_models = [];

    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from table in IO.lift(() => s_models.GetOrCreateValue(doc))
            from live in IO.lift(() => table.GetOrAdd(this, static _ => new LiveModel<TState>()))
            let serial = doc.RuntimeSerialNumber
            let triggers = Marks.Choose(id => Conversions.Present(id == serial, unit)) + AllDocuments
            from shown in live.Show(
                IO.lift(() => Read(doc)).Flatten().OnMainThread,
                triggers,
                () => ignore(table.TryRemove(new KeyValuePair<ReadModel<TState>, LiveModel<TState>>(this, live))))
            select live).OnMainThread;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc) => new(Marks.Label, deliver => Scopes.Attached(In(doc).Bind(live => live.Changed.Subscribe(deliver))));

    public StateReading<TState> State(RhinoDoc doc)
        => new(
            IO.lift(() => s_models.TryGetValue(doc, out ConcurrentDictionary<ReadModel<TState>, LiveModel<TState>>? table)
                && table.TryGetValue(this, out LiveModel<TState>? live)
                ? live.TryCached()
                : Option<TState>.None)
                .Bind(cached => cached.Match(Some: IO.pure, None: () => IO.lift(() => Read(doc)).Flatten()))
                .OnMainThread,
            Changed(doc).Signal().Feed);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private const int MaxRefreshAttempts = 8;

    private sealed record Reading(Option<TState> Current, Option<Transition<TState>> Change, long Mark, bool Stale);

    private sealed record Watch(int Readers, Option<(EnvIO Scope, AsyncSemaphore Gate)> Active);

    private readonly Atom<Reading> _reading = Atom(new Reading(None, None, 0, Stale: true));
    private readonly Atom<Watch> _watch = Atom(new Watch(0, None));

    internal LiveModel() { }

    public TState Value
        => _reading.Value.Current.Match(
            Some: static value => value,
            None: static () => throw new InvalidOperationException($"{nameof(LiveModel<TState>)} has no published state."));

    public HostEvent<Transition<TState>> Changed => HostEvent.Of(_reading).Choose(static reading => reading.Change);

    internal Option<TState> TryCached()
        => _watch.Value.Readers >= 1 && _reading.Value is { Stale: false, Current: var current } ? current : None;

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read, HostEvent<Unit> marks, Action evict)
        => Scopes.Attached(Scopes.Acquired(
                IO.lift(() => _watch.Value.Active).Bind(active => active.Map(IO.pure).IfNone(() =>
                    Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), fresh =>
                        (from gate in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
                         from subscribed in marks.Choose(_ => Some(_reading.Swap(static held => held with { Mark = held.Mark + 1, Stale = true, Change = None }).Mark))
                             .PerTurn().Within(_ => RefreshFromTurn(read, gate))
                         select (Scope: fresh, Gate: gate)).Scoped(Some(fresh)))))
                    .Bind(active => _watch.SwapIO(held => new Watch(held.Readers + 1, Some(active)))).OnMainThread,
                reader => _watch.SwapIO(static held => held.Readers is 1 ? new Watch(0, None) : new Watch(held.Readers - 1, held.Active))
                    .Bind(held => when(held.Readers is 0,
                        _reading.SwapIO(static reading => reading with { Mark = reading.Mark + 1, Stale = true, Change = None }).Map(unit)
                            >> IO.lift(() => {
                                evict();
                                reader.Active.Iter(static active => active.Scope.Dispose());
                            })).As()).OnMainThread)
            .Bind(watch => watch.Active.Match(
                Some: active => EnsureFresh(read, active.Gate),
                None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, typeof(ReadModel<TState>))))));

    private IO<Unit> EnsureFresh(IO<TState> read, AsyncSemaphore gate)
        => IO.liftVAsync(async environment => {
            using AsyncSemaphore.Releaser held = await gate.EnterAsync(environment.Token).ConfigureAwait(false);
            for (int attempt = 0; attempt < MaxRefreshAttempts && _reading.Value.Stale; attempt++)
                await RefreshCore(read).RunAsync(environment).ConfigureAwait(false);
            return _reading.Value.Stale;
        }).Bind(static stale => stale ? IO.fail<Unit>(Fault.Of(RhinoReason.Busy, typeof(ReadModel<TState>))) : unitIO);

    private IO<Unit> RefreshFromTurn(IO<TState> read, AsyncSemaphore gate)
        => IO.liftVAsync(async environment => {
            if (gate.CurrentCount is 0) return await RefreshCore(read).RunAsync(environment).ConfigureAwait(false);
            using AsyncSemaphore.Releaser held = await gate.EnterAsync(environment.Token).ConfigureAwait(false);
            return await RefreshCore(read).RunAsync(environment).ConfigureAwait(false);
        });

    private IO<Unit> RefreshCore(IO<TState> read)
        => _reading.ValueIO.Bind(held => when(held.Stale, read.Bind(next => _reading.SwapIO(current =>
            current.Mark != held.Mark || !current.Stale
                ? current with { Change = None }
                : current with {
                    Current = Some(next),
                    Change = current.Current.Filter(prior => !EqualityComparer<TState>.Default.Equals(prior, next)).Map(prior => new Transition<TState>(prior, next)),
                    Stale = false,
                }).Map(unit))).As());
}
