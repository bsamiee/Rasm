using System.Globalization;
using System.Linq.Expressions;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }
    public Option<ControlForm> Control { get; init; }

    public abstract R Read<R>(FieldReader<TState, R> reader);

    internal abstract Field<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record FieldReader<TState, R> where TState : notnull {
    public abstract R Read<T>(Field<TState, T> field) where T : notnull;

    public abstract R Read<T>(Items<TState, T> items) where T : notnull;
}

public sealed record Field<TState, T>(Property<TState, T> Member) : Field<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Seq<(string Name, T Value)> Presets { get; init; }

    public override Property<TState> Property => Member;

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Field<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Group<TState>.Lifted(this, new Field<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Face = Faced(Face, read),
            Presets = Presets,
        }, read);
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    private static readonly ParameterExpression s_item = Expression.Parameter(typeof(T));
    private static readonly Option<Func<T, Key>> s_identity = StateShape.Of<T>() switch {
        StateShape.Record { Members: var members } => Seq(new Key.Named("Id"), new Key.Named("Name"))
            .Choose(key => members.Find(member => member.Key == key))
            .Head
            .Bind(static member => member.Info)
            .Map(static info => Expression.Lambda<Func<T, object?>>(Expression.Convert(Expression.MakeMemberAccess(s_item, info), typeof(object)), s_item).Compile())
            .Map<Func<T, Key>>(static read => item => read(item) switch {
                Key key => key,
                var value => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{value}")),
            }),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
    };

    public Func<TState, T, bool> Holds { get; init; } = static (_, _) => true;
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Option<Func<T, Key>> Identity { get; init; } = s_identity;
    public Option<Field<TState>> Selected { get; init; }
    public Option<Command<TState>> Added { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;

    public override Property<TState> Property => Member;

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Items<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Group<TState>.Lifted(this, new Items<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Holds = (outer, item) => read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, read),
            Identity = Identity,
            Selected = Selected.Map(field => field.Under(read, write)),
            Added = Added.Map(command => command.Under(read, write)),
            Ordered = Ordered,
            Removable = Removable,
        }, read);
}
