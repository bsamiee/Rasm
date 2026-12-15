using System.Globalization;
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
        => new(Member.Under(read, write)) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            Control = Control,
            Face = Faced(Face, read),
            Presets = Presets,
        };
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    private static readonly Option<Func<T, Key>> s_identity = Identified();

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
        => new(Member.Under(read, write)) {
            Name = Name, Help = Help, Icon = Icon, Keys = Keys, Arrangement = Arrangement, Shown = outer => read(outer).Exists(Shown),
            Control = Control,
            Holds = (outer, item) => read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, read),
            Identity = Identity,
            Selected = Selected.Map(field => field.Under(read, write)),
            Added = Added.Map(command => command.Under(read, write)),
            Ordered = Ordered,
            Removable = Removable,
        };

    private static Option<Func<T, Key>> Identified()
        => StateShape.Of<T>() switch {
            StateShape.Record { Members: var members } => Seq("Id", "Name")
                .Choose(name => members.Find(member => member.Key == new Key.Named(name)))
                .Head
                .Bind(static member => member.Info)
                .Map(StateShape.Held)
                .Map<Func<T, Key>>(static read => item => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{read(item)}"))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
        };
}
