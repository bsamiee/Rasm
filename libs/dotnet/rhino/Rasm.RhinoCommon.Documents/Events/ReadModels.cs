using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

public sealed record ReadModel<TState>(HostEvent<uint> Marks, Func<RhinoDoc, IO<TState>> Read) where TState : notnull {
    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from live in IO.lift(() => doc.RuntimeData.GetValue(this, static _ => new LiveModel<TState>()))
            let serial = doc.RuntimeSerialNumber
            let triggers = Marks.Choose(id => Conversions.Present(id == serial, unit)) + AllDocuments
            from shown in live.Show(IO.lift(() => Read(doc)).Flatten().OnMainThread, triggers)
            select live).OnMainThread;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc) => new(Marks.Label, deliver => In(doc).Bind(live => live.Changed.Subscribe(deliver)));

    public StateReading<TState> State(RhinoDoc doc) => new(In(doc).Map(static live => live.Value).Bracket(), Changed(doc).Signal.Feed);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private sealed record Reading(Option<TState> Current, Option<Transition<TState>> Change, long Mark, bool Stale);

    private readonly Atom<Reading> _reading = Atom(new Reading(None, None, 0, Stale: true));
    private readonly Atom<(int Readers, Option<EnvIO> Scope)> _watch = Atom((0, Option<EnvIO>.None));

    internal LiveModel() { }

    public TState Value => (TState)_reading.Value.Current;

    public HostEvent<Transition<TState>> Changed => HostEvent.Of(_reading).Choose(static reading => reading.Change);

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read, HostEvent<Unit> marks)
        => (from shown in Products.Acquired(
                IO.lift(() => _watch.Value.Scope).Bind(scope => scope.Map(IO.pure).IfNone(() =>
                    Products.Transfer(static () => EnvIO.New(token: CancellationToken.None), fresh =>
                        marks.Choose(_ => Some(_reading.Swap(static held => held with { Mark = held.Mark + 1, Stale = true, Change = None }).Mark))
                            .PerTurn.Within(_ => Refresh(read)).Scoped(Some(fresh)).Map(_ => fresh))))
                    .Bind(scope => _watch.SwapIO(held => (held.Readers + 1, Some(scope)))).OnMainThread,
                reader => _watch.SwapIO(static held => held.Readers is 1 ? (0, None) : (held.Readers - 1, held.Scope))
                    .Bind(held => when(held.Readers is 0,
                        _reading.SwapIO(static reading => reading with { Mark = reading.Mark + 1, Stale = true, Change = None }).Map(unit)
                            >> IO.lift(() => reader.Scope.Iter(static scope => scope.Dispose()))).As()).OnMainThread)
            from refreshed in Refresh(read).RepeatUntil(_ => _reading.Value.Current.IsSome)
            select unit).BracketFail();

    private IO<Unit> Refresh(IO<TState> read)
        => _reading.ValueIO.Bind(held => when(held.Stale, read.Bind(next => _reading.SwapIO(current =>
            current.Mark != held.Mark || !current.Stale
                ? current with { Change = None }
                : current with {
                    Current = Some(next),
                    Change = current.Current.Filter(prior => !EqualityComparer<TState>.Default.Equals(prior, next)).Map(prior => new Transition<TState>(prior, next)),
                    Stale = false,
                }).Map(unit))).As());
}
