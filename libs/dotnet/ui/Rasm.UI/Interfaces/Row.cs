using System.Linq.Expressions;
using System.Numerics;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Media;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {

    // --- [FACE]

    public Option<string> Name { get; init; }
    public Option<string> Help { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    // --- [FACTORIES]

    public static Field<TState, T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => new(Property.Of(member));

    public static Field<TState, T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TInner : notnull where T : notnull
        => new(Property.Of(outer, member));

    public static Items<TState, T> Each<T>(Expression<Func<TState, Seq<T>>> member) where T : notnull => new(Property.Of(member));

    public static Command<TState> Change(string name, Func<TState, Fin<TState>> change) => new Change<TState>(change) { Name = name };

    public static Command<TState> Run(string name, Func<TState, Fin<IO<Unit>>> run) => new Effect<TState>(run) { Name = name };

    public static Offer<TState, T> Choose<T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where T : notnull
        => new(offered, change) { Name = name };

    public static Display<TState> At<T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(new Bound<T>(new Key.Named(name), name, reading(state, at), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, name))) {
            Domain = scale.Map(static Domain<T> (held) => new Domain<T>.Measured(held)).IfNone(() => new Domain<T>.Any()),
        }))) { Name = name };

    public static Display<TState> Show(string name, Func<TState, View> view) => new((state, _) => Some(view(state))) { Name = name };

    // --- [LIFTING]

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, Func<TOuter, Option<TState>> read) where TOuter : notnull where T : notnull
        => (outer, value) => read(outer).Map(state => face(state, value)).IfNone(() => Item<T>.Named(outer, value));
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull;

public readonly record struct Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);
