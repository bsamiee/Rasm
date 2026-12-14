using System.Collections.Generic;
using Rhino;

namespace Rasm.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

internal sealed record LiveState<TState>(TState Before, TState After, int Shown, bool Stale, long Revision, long Mark);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private readonly Atom<LiveState<TState>> _state;

    internal LiveModel(TState initial) => _state = Atom(new LiveState<TState>(initial, initial, Shown: 0, Stale: false, Revision: 0, Mark: 0));

    public TState Value => _state.Value.After;

    public HostEvent<Transition<TState>> Changed
        => Subscriptions.Changed(_state).DistinctUntilChanged(static _ => unit, static held => held.Revision).Choose(static held => Some(new Transition<TState>(held.Before, held.After)));

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read)
        => (from shown in _state.SwapIO(static held => held with { Shown = held.Shown + 1 })
            from hidden in Products.Released(_state.SwapIO(static held => held with { Shown = held.Shown - 1 }).Map(unit))
            select shown).Uninterruptible()
            .Bind(shown => when(shown.Stale, Publish(read, shown.Mark)).As());

    internal IO<Unit> Refresh(IO<TState> read)
        => _state.SwapIO(static held => held with { Stale = true, Mark = held.Mark + 1 })
            .Bind(held => when(held.Shown > 0, Publish(read, held.Mark)).As());

    private IO<Unit> Publish(IO<TState> read, long mark)
        => read.Bind(next => _state.SwapIO(held => held switch {
            { Stale: true } when held.Mark == mark && EqualityComparer<TState>.Default.Equals(held.After, next) => held with { Stale = false },
            { Stale: true } when held.Mark == mark => held with { Before = held.After, After = next, Stale = false, Revision = held.Revision + 1 },
            _ => held,
        }).Map(unit));
}

public sealed class ReadModel<TState>(Seq<HostEvent<Option<uint>>> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    private readonly HostEvent<Option<uint>> _marked = Subscriptions.Merged(marks);
    private bool _attached;

    public IO<LiveModel<TState>> Watch(RhinoDoc doc)
        => from watching in IO.lift(() => Interlocked.Exchange(ref _attached, value: true))
           from attached in unless(watching,
               (Products.Released(() => Interlocked.Exchange(ref _attached, value: false))
                   >> _marked.Coalesced(static serial => serial, static _ => unit).Attach(Refresh)).BracketFail().Scoped()).As()
           from found in Held(doc)
           from live in found.Match(Some: IO.pure, None: () => Registered(doc))
           from shown in live.Show(read(doc))
           select live;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc)
        => new(_marked.Label, deliver => Watch(doc).Bind(live => live.Changed.Attach(deliver)));

    private IO<Option<LiveModel<TState>>> Held(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(this)));

    private IO<LiveModel<TState>> Registered(RhinoDoc doc)
        => read(doc).Bind(initial => IO.lift(() => doc.RuntimeData.GetValue(this, _ => new LiveModel<TState>(initial))));

    private IO<Unit> Refresh(HashMap<Option<uint>, Unit> marked)
        => from docs in IO.lift(() => marked.ContainsKey(Option<uint>.None)
            ? Conversions.Rows(RhinoDoc.OpenDocuments())
            : toSeq(marked.Keys).Somes().Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Strict())
           from refreshed in Products.Each(docs.Map(doc => Held(doc).Bind(found => found.Traverse(live => live.Refresh(read(doc))).As())))
           select unit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ReadModel {
    public static HostEvent<Option<uint>> Marks<TArgs>(DocumentEvent<TArgs> row)
        => row.Choose(args => Some(row.Serial(args)));

    public static HostEvent<Option<uint>> Marks<TArgs>(HostEvent<TArgs> row)
        => row.Choose(static _ => Some(Option<uint>.None));
}
