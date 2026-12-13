using System.Collections.Generic;
using Rhino;

namespace Rasm.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Transition<TState>(TState Before, TState After);

internal sealed record LiveState<TState>(TState Before, TState After, int Shown, bool Stale, long Revision, long Mark);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LiveModel<TState> where TState : notnull {

    // --- [STATE]

    private readonly Ref<LiveState<TState>> _state;

    internal LiveModel(TState initial) => _state = Ref(new LiveState<TState>(initial, initial, Shown: 0, Stale: false, Revision: 0, Mark: 0));

    public TState Value => _state.Value.After;

    public HostEvent<Transition<TState>> Changed
        => Subscriptions.Changed(_state).DistinctUntilChanged(static _ => unit, static held => held.Revision).Choose(static held => Some(new Transition<TState>(held.Before, held.After)));

    // --- [VISIBILITY]

    internal IO<Unit> Show(IO<TState> read)
        => from shown in atomicIO(() => _state.Swap(static held => held with { Shown = held.Shown + 1 }))
           from hidden in Products.Released(() => atomic(() => _state.Swap(static held => held with { Shown = held.Shown - 1 })))
           from fresh in when(shown.Stale, Publish(read, shown.Mark)).As()
           select unit;

    internal IO<Unit> Refresh(IO<TState> read)
        => atomicIO(() => _state.Swap(static held => held with { Stale = true, Mark = held.Mark + 1 }))
            .Bind(held => when(held.Shown > 0, Publish(read, held.Mark)).As());

    private IO<Unit> Publish(IO<TState> read, long mark)
        => read.Bind(next => _state.Exchange(held => held switch {
            { Stale: true } when held.Mark == mark && EqualityComparer<TState>.Default.Equals(held.After, next) => held with { Stale = false },
            { Stale: true } when held.Mark == mark => held with { Before = held.After, After = next, Stale = false, Revision = held.Revision + 1 },
            _ => held,
        }).Map(unit));
}

public sealed class ReadModel<TState>(Seq<HostEvent<Option<uint>>> marks, Func<RhinoDoc, IO<TState>> read) where TState : notnull {
    private readonly HostEvent<Option<uint>> _marked = Subscriptions.Merged(marks);
    private readonly Ref<bool> _attached = Ref(value: false);

    public IO<LiveModel<TState>> Watch(RhinoDoc doc)
        => from attached in _attached.Exchange(static _ => true).Bind(prior => unless(prior, _marked.Coalesced(static serial => serial, static _ => unit).Attach(Refresh).Scoped()).As())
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
        => from docs in IO.lift(() => toSeq(marked.Keys).Exists(static serial => serial.IsNone)
            ? Conversions.Rows(RhinoDoc.OpenDocuments())
            : toSeq(marked.Keys).Somes().Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Strict())
           from refreshed in Products.Each(docs.Map(doc => Held(doc).Bind(found => found.Match(Some: live => live.Refresh(read(doc)), None: static () => IO.pure(unit)))))
           select unit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ReadModel {
    public static HostEvent<Option<uint>> Marks<TArgs>(DocumentEvent<TArgs> row)
        => row.Choose(args => Some(row.Serial(args)));

    public static HostEvent<Option<uint>> Marks<TArgs>(HostEvent<TArgs> row)
        => row.Choose(static _ => Some(Option<uint>.None));
}
