using System.ComponentModel;
using System.Globalization;
using Rasm.Editing.Properties;

namespace Rasm.Editing.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Item<T>(string Name) where T : notnull {
    internal static Option<Func<T, Key>> Identifier { get; } = StateShape.Of<T>() is StateShape.Record { Members: var members }
        ? members.Find(static member => member.Identifies).Map<Func<T, Key>>(member => item => member.Held(item).Map(Item.KeyOf).IfNone(() => Item.KeyOf(item)))
        : None;

    internal Option<Func<CultureInfo, string>> Format { get; init; }
    public Seq<string> Terms { get; init; }
    public bool Pinned { get; init; }
    public bool Omitted { get; init; }
    public Option<string> Section { get; init; }
    public Option<RowAppearance> Appearance { get; init; }
    public Option<string> Note { get; init; }
    public Option<string> Reading { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<Field<T, bool>> On { get; init; }
    public Option<Field<T>> Value { get; init; }
    public Seq<Group<T>> Body { get; init; }
    public Seq<Command<T>> Actions { get; init; }

    public IndexEntry Index => new(Name.Cons(Note.ToSeq()) + Terms + Section.ToSeq()) { Section = Section, Pinned = Pinned };

    public Item<T> In(CultureInfo culture) => Format.Map(format => this with { Name = format(culture) }).IfNone(this);

    public Item<TOuter> Under<TOuter>(StateScope<TOuter, T> scope) where TOuter : notnull
        => new(scope.Language.Bind(held => Format.Map(format => format(held.Culture))).IfNone(() => scope.Worded(Name))) {
            Format = Format,
            Terms = Terms.Map(scope.Worded),
            Pinned = Pinned,
            Omitted = Omitted,
            Section = Section.Map(scope.Worded),
            Appearance = Appearance.Map(held => held.Under(scope)),
            Note = Note.Map(scope.Worded),
            Reading = Reading,
            Progress = Progress,
            On = On.Map(on => on.Under(scope)),
            Value = Value.Map(value => value.Under(scope)),
            Body = Body.Map(group => group.Under(scope)),
            Actions = Actions.Map(action => action.Under(scope)),
        };

    internal Item<T> Rewritten<TRow>(Func<TRow, Option<TRow>> change) where TRow : Row
        => this with {
            On = On.Bind(on => on.Rewritten(change)),
            Value = Value.Bind(value => value.Rewritten(change)),
            Body = Body.Rewritten(change),
            Actions = Actions.Rewritten(change),
        };
}

[Description("What a list reads of every item it holds. It makes the item itself once that comes into view, so thousands stay quick")]
public sealed record IndexEntry(Seq<string> Texts) {
    public Option<string> Section { get; init; }
    public bool Pinned { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Item {
    public static Item<T> Of<T>(T value) where T : notnull
        => StateShape.Of<T>().Named(value).Match(Some: static name => new Item<T>(name), None: () =>
            new Item<T>(string.Create(CultureInfo.InvariantCulture, $"{value}")) { Format = Some<Func<CultureInfo, string>>(culture => string.Create(culture, $"{value}")) });

    [Description("How the member of a type that carries a key names its values")]
    public static Option<Func<T, Key>> Identifier<T>() where T : notnull => Item<T>.Identifier;

    public static Key KeyOf(object value) => value is Key key ? key : new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{value}"));

    public static Item<T> Named<TState, T>(TState _, T value) where T : notnull => Of(value);
}
