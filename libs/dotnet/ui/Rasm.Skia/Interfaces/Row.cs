using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Media;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {
    private readonly Option<Option<Icon>> _icon;

    private protected Row() { }

    // --- [FACE]

    public Option<string> Name { get => field || Source.Map(static held => held.Name); init; }
    public Option<string> Help { get => field || Source.Bind(static held => held.Help); init; }
    public Seq<string> Terms { get; init; }
    public Option<Icon> Icon { get => _icon.IfNone(() => Name.Bind(static name => Row.EmbeddedIcon(typeof(TState).Assembly, name))); init => _icon = Some(value); }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
    public Option<Key> Key { get => field || Source.Map(static held => held.Key) || Name.Map(static Key (name) => new Key.Named(name)); init; }

    private Option<Property<TState>> Source => this is Field<TState> held ? Some(held.Property) : None;
    internal virtual Seq<Row<TState>> Children => [];
    internal Option<Key> TemplateKey { get => field || Key; init; }

    // --- [COMPOSITION]

    public abstract Row<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull;

    private protected TRow Lifted<TOuter, TRow>(TRow lifted, StateScope<TOuter, TState> scope) where TOuter : notnull where TRow : Row<TOuter>
        => lifted with {
            Name = Name.Map(scope.Worded),
            Key = Key.Map(scope.Qualify),
            TemplateKey = TemplateKey,
            Terms = Terms.Map(scope.Worded),
            Help = Help.Map(scope.Worded),
            Icon = Icon,
            Keys = Keys,
            Arrangement = Arrangement,
            Shown = outer => scope.Read(outer).Exists(Shown),
        };

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, StateScope<TOuter, TState> scope) where TOuter : notnull where T : notnull
        => (outer, value) => scope.Language.Fold(scope.Read(outer).Map(state => face(state, value)).IfNone(() => Item.Of(value)),
            static (item, held) => item.Under(StateScope.Localized<T>(held.Messages, held.Culture)));
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull {
    public override Display<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope)
        => Lifted(new Display<TOuter>((outer, spot) => scope.Read(outer).Bind(state => View(state, spot))), scope);
}

public sealed record Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Row {
    private static readonly ConditionalWeakTable<Assembly, ICache<string, Option<Icon>>> s_icons = [];

    internal static Option<Icon> EmbeddedIcon(Assembly assembly, string name)
        => s_icons.GetValue(assembly, static _ => new ConcurrentLruBuilder<string, Option<Icon>>()
            .WithKeyComparer(StringComparer.Ordinal).WithAtomicGetOrAdd().Build())
            .GetOrAdd(name, static (icon, source) => Icon.Embedded(source, icon).ToOption(), assembly);

    // --- [FIELDS]

    public static Field<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>>? write = null) where TState : notnull where T : notnull
        => new(write is null ? Property.Of(member) : Property.Of(member, write));

    public static Field<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull => new(Property.Of(outer, member));

    public static Field<TState, T> Of<TState, T>(Property<TState, T> property) where TState : notnull where T : notnull => new(property);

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

    public static Update<TState> Change<TState>(string name, Func<TState, Fin<TState>> change) where TState : notnull => new(change) { Name = name };

    public static Operation<TState> Run<TState>(string name, Func<TState, Fin<IO<Unit>>> run) where TState : notnull => new(run) { Name = name };

    public static Offer<TState, T> Choose<TState, T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where TState : notnull where T : notnull
        => new(offered, change) { Name = name };

    // --- [DISPLAYS]

    public static Display<TState> At<TState, T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where TState : notnull where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(scale.Fold(
            Bound.Reading(new Key.Named(name), name, reading(state, at)),
            static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };

    public static Display<TState> Show<TState>(string name, Func<TState, View> view) where TState : notnull => new((state, _) => Some(view(state))) { Name = name };
}
