using System.Collections.Generic;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public sealed record Change(Func<TState, Fin<TState>> Apply) : Command<TState> {
        public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

        public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

        public override Command<TOuter>.Change Under<TOuter>(StateScope<TOuter, TState> scope)
            => Lifted(new Command<TOuter>.Change(outer => scope.Changed(outer, Apply)) { Emphasis = Emphasis }, scope);
    }

    public sealed record Run(Func<TState, Fin<IO<Unit>>> Effect) : Command<TState> {
        public override Func<TState, Fin<Unit>> Ready => state => Effect(state).Map(static _ => unit);

        public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

        public override Command<TOuter>.Run Under<TOuter>(StateScope<TOuter, TState> scope)
            => Lifted(new Command<TOuter>.Run(outer => scope.Require(outer).Bind(Effect)) { Emphasis = Emphasis }, scope);
    }

    public sealed record Choose<T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where T : notnull {
        public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
        public Option<Func<T, Key>> Identity { get; init; } = Item<T>.Identifier;

        public override Func<TState, Fin<Unit>> Ready
            => state => Offered(state).FoldWhile(
                Fin.Fail<Unit>(Fault.Of(EditingReason.Missing, typeof(T))),
                (held, item) => held | Apply(state, item).Map(static _ => unit),
                static step => step.State.IsFail);

        public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

        public override Command<TOuter>.Choose<T> Under<TOuter>(StateScope<TOuter, TState> scope)
            => Lifted(new Command<TOuter>.Choose<T>(
                outer => scope.Read(outer).ToSeq().Bind(Offered),
                (outer, item) => scope.Changed(outer, state => Apply(state, item))) {
                Face = Faced(Face, scope),
                Identity = Identity,
                Emphasis = Emphasis,
            }, scope);

        internal override Choose<T> Beneath<TRow>(Func<TRow, Option<TRow>> change)
            => this with { Face = (state, item) => Face(state, item).Rewritten(change) };

        public Change Choice(T value, Item<T> face, Key owner, uint position)
            => new(state => Offered(state).Exists(candidate => EqualityComparer<T>.Default.Equals(candidate, value))
                ? Apply(state, value) : Fault.Of(EditingReason.Missing, value)) {
                Key = Identity.Map(identify => identify(value)).IfNone(() => new Key.Ordinal(position)).Under(owner),
                Name = face.Name, Resource = (typeof(TState).Assembly, face.Name), Help = face.Note, Terms = face.Terms, Appearance = face.Appearance, Emphasis = Emphasis, Shown = Shown,
            };
    }

    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    private Command() { }

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract TResult Read<TResult>(CommandReader<TState, TResult> reader);

    public abstract override Command<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope);

    internal override Command<TState> Beneath<TRow>(Func<TRow, Option<TRow>> change) => this;
}

public abstract record CommandReader<TState, TResult> where TState : notnull {
    public abstract TResult Read(Command<TState>.Change change);

    public abstract TResult Read(Command<TState>.Run effect);

    public abstract TResult Read<T>(Command<TState>.Choose<T> offer) where T : notnull;
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new();
    public static readonly Emphasis Primary = new();
    public static readonly Emphasis Destructive = new();
}
