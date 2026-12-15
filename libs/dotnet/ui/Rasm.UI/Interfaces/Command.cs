using Rasm.UI.Editing;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    internal abstract Command<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new(), Primary = new(), Destructive = new();
}

public sealed record Change<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    internal override Change<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new(new Edit<TState>(EditPhase.Commit, Apply).In(read, write).Change) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            Emphasis = Emphasis,
        };
}

public sealed record Effect<TState>(Func<TState, Fin<IO<Unit>>> Run) : Command<TState> where TState : notnull {
    public new Func<TState, Fin<IO<Unit>>> Run { get; init; } = Run;

    public override Func<TState, Fin<Unit>> Ready => state => Run(state).Map(static _ => unit);

    internal override Effect<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new(outer => read(outer).ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(Run)) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            Emphasis = Emphasis,
        };
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state)
            .Map(item => Apply(state, item).Map(static _ => unit))
            .Fold(FinFail<Unit>(Fault.Of(UIReason.Missing, typeof(T))), static (held, next) => held | next);

    internal override Offer<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new(outer => read(outer).ToSeq().Bind(Offered), (outer, item) => new Edit<TState>(EditPhase.Commit, state => Apply(state, item)).In(read, write).Change(outer)) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            Emphasis = Emphasis,
            Face = Faced(Face, read),
        };
}
