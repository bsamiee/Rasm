using Rasm.Skia.Editing;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract TResult Read<TResult>(CommandReader<TState, TResult> reader);

    internal Command<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, Within(read, write) with { Emphasis = Emphasis }, read);

    private protected abstract Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record CommandReader<TState, TResult> where TState : notnull {
    public abstract TResult Read(Update<TState> change);

    public abstract TResult Read(Operation<TState> effect);

    public abstract TResult Read<T>(Offer<TState, T> offer) where T : notnull;
}

public sealed record Update<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Update<TOuter>(new Edit<TState>(EditPhase.Commit, Apply).In(read, write).Change);
}

public sealed record Operation<TState>(Func<TState, Fin<IO<Unit>>> Effect) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Effect(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Operation<TOuter>(outer => read(outer).ToFin(Fault.Of(SkiaReason.Missing, typeof(TState))).Bind(Effect));
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state).FoldWhile(
            Fin.Fail<Unit>(Fault.Of(SkiaReason.Missing, typeof(T))),
            (held, item) => held | Apply(state, item).Map(static _ => unit),
            static step => step.State.IsFail);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Offer<TOuter, T>(
            outer => read(outer).ToSeq().Bind(Offered),
            (outer, item) => new Edit<TState>(EditPhase.Commit, state => Apply(state, item)).In(read, write).Change(outer)) {
            Face = Faced(Face, read),
        };
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new();
    public static readonly Emphasis Primary = new();
    public static readonly Emphasis Destructive = new();
}
