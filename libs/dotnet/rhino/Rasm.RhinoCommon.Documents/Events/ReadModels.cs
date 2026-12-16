using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

internal sealed record LiveState<TState>(TState Before, TState After, int Shown, bool Stale, bool Published, long Mark);

public sealed record ReadModel<TState>(HostEvent<uint> Marks, Func<RhinoDoc, IO<TState>> Read) where TState : notnull {
    public HostEvent<Unit> AllDocuments { get; init; } = HostEvent.Empty<Unit>();

    public IO<LiveModel<TState>> In(RhinoDoc doc)
        => (from found in IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(this)))
            from live in found.Map(static held => IO.pure(held)).IfNone(() => Added(doc))
            from shown in live.Show(Read(doc), Triggers(doc))
            select live).OnMainThread;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc) => new(Marks.Label, deliver => In(doc).Bind(live => live.Changed.Subscribe(deliver)));

    public StateReading<TState> State(RhinoDoc doc) => new(In(doc).Map(static live => live.Value).Bracket(), Changed(doc).Signal.Feed);

    private IO<LiveModel<TState>> Added(RhinoDoc doc)
        => (from marked in atomIO(value: false)
            from watched in Triggers(doc).Within(_ => marked.SwapIO(static _ => true).Map(static _ => unit))
            from initial in Read(doc)
            from live in IO.lift(() => doc.RuntimeData.GetValue(this, _ => new LiveModel<TState>(initial)))
            from missed in when(marked.Value, live.Refresh(Read(doc))).As()
            select live).Bracket();

    private HostEvent<Unit> Triggers(RhinoDoc doc) => Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)) + AllDocuments;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private readonly Atom<LiveState<TState>> _state;

    private readonly Ref<Option<Owned<Unit>>> _watch = Ref(Option<Owned<Unit>>.None);

    internal LiveModel(TState initial) => _state = Atom(new LiveState<TState>(initial, initial, Shown: 0, Stale: false, Published: false, Mark: 0));

    public TState Value => _state.Value.After;

    public HostEvent<Transition<TState>> Changed
        => HostEvent.Of(_state).Choose(static held => Conversions.Present(held.Published, new Transition<TState>(held.Before, held.After)));

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read, Option<HostEvent<Unit>> marks = default)
        => (from shown in _state.SwapIO(static held => held with { Shown = held.Shown + 1, Published = false })
            from watched in when(shown.Shown is 1, Products.Replace(_watch, marks.IfNone(HostEvent.Empty<Unit>).PerTurn.Within(_ => Refresh(read))).Scoped()).As()
            from hidden in Products.Released(_state.SwapIO(static held => held with { Shown = held.Shown - 1, Stale = held.Stale || held.Shown is 1, Published = false })
                .Bind(held => when(held.Shown is 0, Products.Clear(_watch)).As()))
            select shown).Uninterrupted
            .Bind(shown => when(shown.Stale, Publish(read, shown.Mark)).As());

    internal IO<Unit> Refresh(IO<TState> read)
        => _state.SwapIO(static held => held with { Stale = true, Published = false, Mark = held.Mark + 1 })
            .Bind(held => when(held.Shown > 0, Publish(read, held.Mark)).As());

    private IO<Unit> Publish(IO<TState> read, long mark)
        => read.Bind(next => _state.SwapIO(held => held switch {
            { Stale: true } when held.Mark == mark && !EqualityComparer<TState>.Default.Equals(held.After, next)
                => held with { Before = held.After, After = next, Stale = false, Published = true },
            _ => held with { Stale = held.Stale && held.Mark != mark, Published = false },
        }).Map(static _ => unit));
}
