using System.Collections.Generic;
using Rhino;

namespace Rasm.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

internal sealed record LiveState<TState>(TState Before, TState After, int Shown, bool Stale, bool Published, long Mark);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private readonly Atom<LiveState<TState>> _state;

    internal LiveModel(TState initial) => _state = Atom(new LiveState<TState>(initial, initial, Shown: 0, Stale: false, Published: false, Mark: 0));

    public TState Value => _state.Value.After;

    public HostEvent<Transition<TState>> Changed
        => Subscriptions.Changed(_state).Choose(static held => held.Published ? Some(new Transition<TState>(held.Before, held.After)) : None);

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read)
        => (from shown in _state.SwapIO(static held => held with { Shown = held.Shown + 1, Published = false })
            from hidden in Products.Released(_state.SwapIO(static held => held with { Shown = held.Shown - 1, Published = false }).Map(unit))
            select shown).Uninterruptible()
            .Bind(shown => when(shown.Stale, Publish(read, shown.Mark)).As());

    internal IO<Unit> Refresh(IO<TState> read)
        => _state.SwapIO(static held => held with { Stale = true, Published = false, Mark = held.Mark + 1 })
            .Bind(held => when(held.Shown > 0, Publish(read, held.Mark)).As());

    private IO<Unit> Publish(IO<TState> read, long mark)
        => read.Bind(next => _state.SwapIO(held => held switch {
            { Stale: true } when held.Mark == mark && !EqualityComparer<TState>.Default.Equals(held.After, next) => held with { Before = held.After, After = next, Stale = false, Published = true },
            _ => held with { Stale = held.Stale && held.Mark != mark, Published = false },
        }).Map(unit));
}

public sealed class ReadModel<TState>(Seq<HostEvent<Option<uint>>> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    private readonly HostEvent<Option<uint>> _marked = Subscriptions.Merged(marks);
    private readonly Atom<long> _refreshes = Atom(0L);
    private bool _attached;

    public IO<LiveModel<TState>> Watch(RhinoDoc doc)
        => from attached in IO.lift(() => _attached).Bind(held => unless(held, Attached)).OnUiThread()
           from found in Held(doc)
           from live in found.Match(Some: IO.pure, None: () => Registered(doc))
           from shown in live.Show(read(doc))
           select live;

    public HostEvent<Transition<TState>> Changed(RhinoDoc doc)
        => new(_marked.Label, (delivery, deliver) => Watch(doc).Bind(live => live.Changed.Raised(delivery, deliver)));

    private IO<Unit> Attached
        => (_marked.Coalesced(static serial => serial, static _ => unit).Attach(Refresh)
            >> Products.Changed(() => _attached, value => _attached = value, value: true)).BracketFail().Scoped();

    private IO<Option<LiveModel<TState>>> Held(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<LiveModel<TState>>(this)));

    private IO<LiveModel<TState>> Registered(RhinoDoc doc)
        => from before in _refreshes.ValueIO
           from initial in read(doc)
           from live in IO.lift(() => doc.RuntimeData.GetValue(this, _ => new LiveModel<TState>(initial)))
           from missed in unless(_refreshes.ValueIO.Map(now => now == before), live.Refresh(read(doc))).As()
           select live;

    private IO<Unit> Refresh(HashMap<Option<uint>, Unit> marked)
        => from counted in _refreshes.SwapIO(static count => count + 1)
           from docs in IO.lift(() => marked.ContainsKey(Option<uint>.None)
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
