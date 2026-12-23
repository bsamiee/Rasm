using System.Collections.Generic;
using Rasm.Skia.Editing;

namespace Rasm.Skia.Interfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract TResult Read<TResult>(CommandReader<TState, TResult> reader);

    public abstract override Command<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope);
}

public abstract record CommandReader<TState, TResult> where TState : notnull {
    public abstract TResult Read(Update<TState> change);

    public abstract TResult Read(Operation<TState> effect);

    public abstract TResult Read<T>(Offer<TState, T> offer) where T : notnull;
}

public sealed record Update<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    public override Update<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Update<TOuter>(outer => scope.Changed(outer, Apply)) { Emphasis = Emphasis }, scope);
}

public sealed record Operation<TState>(Func<TState, Fin<IO<Unit>>> Effect) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Effect(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    public override Operation<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Operation<TOuter>(outer => scope.Require(outer).Bind(Effect)) { Emphasis = Emphasis }, scope);
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
    public Option<Func<T, Key>> Identity { get; init; } = Item<T>.Identifier;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state).FoldWhile(
            Fin.Fail<Unit>(Fault.Of(SkiaReason.Missing, typeof(T))),
            (held, item) => held | Apply(state, item).Map(static _ => unit),
            static step => step.State.IsFail);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    public override Offer<TOuter, T> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Offer<TOuter, T>(
            outer => scope.Read(outer).ToSeq().Bind(Offered),
            (outer, item) => scope.Changed(outer, state => Apply(state, item))) {
            Face = Faced(Face, scope),
            Identity = Identity,
            Emphasis = Emphasis,
        }, scope);

    public Update<TState> Choice(T value, Item<T> face, Key owner, uint position)
        => new(state => Offered(state).Exists(candidate => EqualityComparer<T>.Default.Equals(candidate, value))
            ? Apply(state, value) : Fault.Of(SkiaReason.Missing, value)) {
            Key = Identity.Map(identify => identify(value)).IfNone(() => new Key.Ordinal(position)).Under(owner),
            Name = face.Name, Icon = face.Icon || Row.EmbeddedIcon(typeof(TState).Assembly, face.Name), Help = face.Note, Terms = face.Terms,
            Emphasis = Emphasis, Shown = Shown,
        };
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new();
    public static readonly Emphasis Primary = new();
    public static readonly Emphasis Destructive = new();
}
