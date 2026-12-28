using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using Rasm.Editing.Properties;
using SuperLinq;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record RowAppearance {
    public virtual RowAppearance Under<TOuter, TState>(StateScope<TOuter, TState> scope) where TOuter : notnull where TState : notnull => this;
}

public abstract record Row {
    private sealed record Opening<TState>(Property<TState> Member) : IShapeReader<Field<TState>> where TState : notnull {
        public Field<TState> Read<T>() where T : notnull
            => Member is Property<TState, T> typed ? new Field<TState, T>(typed) : Fault.Of(EditingReason.Unfit, Member.Key).Throw<Field<TState>>();
    }

    public Option<string> Name { get => field || Origin.Map(static held => held.Name); init; }
    public Option<string> Help { get => field || Origin.Bind(static held => held.Help); init; }
    public Seq<string> Terms { get; init; }
    public Option<Key> Key { get => field || Origin.Map(static held => held.Key) || Name.Map(static Key (name) => new Key.Named(name)); init; }
    public Option<Key> TemplateKey { get => field || Key; init; }
    public Option<(Assembly Assembly, string Name)> Resource { get => field || Name.Map(name => (Assembly: Home, Name: name)); init; }
    public Option<RowAppearance> Appearance { get; init; }

    private protected Row() { }

    private protected abstract Assembly Home { get; }

    private protected virtual Option<(string Name, Option<string> Help, Key Key)> Origin => None;

    internal abstract Row Beneath<TRow>(Func<TRow, Option<TRow>> change) where TRow : Row;

    // --- [FIELDS]

    public static Field<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>>? write = null) where TState : notnull where T : notnull
        => new(write is null ? Property.Of(member) : Property.Of(member, write));

    public static Field<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull => new(Property.Of(outer, member));

    public static Field<TState, T> Of<TState, T>(Property<TState, T> property) where TState : notnull where T : notnull => new(property);

    public static Field<TState> Of<TState>(Property<TState> property) where TState : notnull => property.Open(new Opening<TState>(property));

    public static Field<TState, T> Of<TState, T>(string name, Func<TState, Option<T>> read, Func<TState, T, Fin<TState>>? write = null,
        Func<TState, Domain<T>>? domain = null, Option<Key> key = default) where TState : notnull where T : notnull {
        Property<TState, T> member = Member(name, read, write, key);
        return new(domain is null ? member : member with { Domain = domain });
    }

    public static Items<TState, T> Each<TState, T>(Expression<Func<TState, Seq<T>>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static Items<TState, T> Each<TState, T>(Property<TState, Seq<T>> property) where TState : notnull where T : notnull => new(property);

    public static Items<TState, T> Each<TState, T>(string name, Func<TState, Option<Seq<T>>> read, Func<TState, Seq<T>, Fin<TState>>? write = null, Option<Key> key = default)
        where TState : notnull where T : notnull => new(Member(name, read, write, key));

    private static Property<TState, T> Member<TState, T>(string name, Func<TState, Option<T>> read, Func<TState, T, Fin<TState>>? write, Option<Key> key)
        where TState : notnull where T : notnull => new(key.IfNone(() => new Key.Named(name)), name, read) { Write = Optional(write) };

    // --- [COMMANDS]

    public static Command<TState>.Change Change<TState>(string name, Func<TState, Fin<TState>> change) where TState : notnull => new(change) { Name = name };

    public static Command<TState>.Run Run<TState>(string name, Func<TState, Fin<IO<Unit>>> run) where TState : notnull => new(run) { Name = name };

    public static Command<TState>.Choose<T> Choose<TState, T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where TState : notnull where T : notnull
        => new(offered, change) { Name = name };
}

public closed record Row<TState> : Row where TState : notnull {
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public virtual Seq<Row<TState>> Children => [];

    private protected Row() { }

    private protected sealed override Assembly Home => typeof(TState).Assembly;

    public Seq<Row<TState>> Preorder() => toSeq(SuperEnumerable.TraverseDepthFirst(this, static row => row.Children));

    public abstract Row<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull;

    internal abstract override Row<TState> Beneath<TRow>(Func<TRow, Option<TRow>> change);

    private protected TRow Lifted<TOuter, TRow>(TRow lifted, StateScope<TOuter, TState> scope) where TOuter : notnull where TRow : Row<TOuter>
        => lifted with {
            Name = Name.Map(scope.Worded),
            Key = Key.Map(scope.Qualify),
            TemplateKey = TemplateKey,
            Terms = Terms.Map(scope.Worded),
            Help = Help.Map(scope.Worded),
            Resource = Resource,
            Appearance = Appearance.Map(held => held.Under(scope)),
            Shown = outer => scope.Read(outer).Exists(Shown),
        };

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, StateScope<TOuter, TState> scope) where TOuter : notnull where T : notnull
        => (outer, value) => scope.Language.Fold(scope.Read(outer).Map(state => face(state, value)).IfNone(() => Item.Of(value)),
            static (item, held) => item.Under(StateScope.Localized<T>(held.Messages, held.Culture)));
}

public abstract record Display<TState> : Row<TState> where TState : notnull {
    private protected Display() { }

    public abstract override Display<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope);

    internal sealed override Display<TState> Beneath<TRow>(Func<TRow, Option<TRow>> change) => this;
}

public sealed record Display<TState, TContent>(Func<TState, Option<Spot>, Option<TContent>> Content) : Display<TState> where TState : notnull where TContent : notnull {
    public override Display<TOuter, TContent> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Display<TOuter, TContent>((outer, spot) => scope.Read(outer).Bind(state => Content(state, spot))), scope);
}

public sealed record Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);
