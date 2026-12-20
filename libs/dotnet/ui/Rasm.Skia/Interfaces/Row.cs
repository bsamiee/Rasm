using System.Linq.Expressions;
using System.Numerics;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Media;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {

    // --- [FACE]

    public Option<string> Name {
        get
            => field || this switch {
                Field<TState> held => Some(held.Property.Name),
                Command<TState> or Display<TState> or Group<TState> => None,
            };
        init;
    }

    public Seq<string> Terms { get; init; }
    public Option<string> Help { get; init; }
    public Option<Icon> Icon { get => field || Name.Bind(static name => Media.Icon.Embedded(typeof(TState).Assembly, name).ToOption()); init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Option<Key> Key {
        get => this switch {
            Field<TState> held => held.Property.Key,
            Command<TState> or Display<TState> or Group<TState> => field || Name.Map(static name => (Key)new Key.Named(name)),
        };
        init;
    }

    // --- [LIFTING]

    private protected static TRow Lifted<TOuter, TRow>(Row<TState> row, TRow lifted, Func<TOuter, Option<TState>> read) where TOuter : notnull where TRow : Row<TOuter>
        => (TRow)(((Row<TOuter>)lifted) with {
            Name = row.Name,
            Key = row.Key,
            Terms = row.Terms,
            Help = row.Help,
            Icon = row.Icon,
            Keys = row.Keys,
            Arrangement = row.Arrangement,
            Shown = outer => read(outer).Exists(row.Shown),
        });

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, Func<TOuter, Option<TState>> read) where TOuter : notnull where T : notnull
        => (outer, value) => read(outer).Map(state => face(state, value)).IfNone(() => Item.Named(outer, value));
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull;

public sealed record Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Row {
    public static Field<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static Field<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull => new(Property.Of(outer, member));

    public static Items<TState, T> Each<TState, T>(Expression<Func<TState, Seq<T>>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static Update<TState> Change<TState>(string name, Func<TState, Fin<TState>> change) where TState : notnull => new(change) { Name = name };

    public static Operation<TState> Run<TState>(string name, Func<TState, Fin<IO<Unit>>> run) where TState : notnull => new(run) { Name = name };

    public static Offer<TState, T> Choose<TState, T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where TState : notnull where T : notnull
        => new(offered, change) { Name = name };

    public static Display<TState> At<TState, T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where TState : notnull where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(scale.Fold(
            Bound.Reading(new Key.Named(name), name, reading(state, at)),
            static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };

    public static Display<TState> Show<TState>(string name, Func<TState, View> view) where TState : notnull => new((state, _) => Some(view(state))) { Name = name };
}
