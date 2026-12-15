using System.Globalization;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Media;
using SkiaSharp;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Item<T>(string Name) where T : notnull {
    public Option<string> Section { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<ItemPicture> Picture { get; init; }
    public Option<string> Note { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<Field<T, bool>> On { get; init; }
    public Option<Field<T>> Value { get; init; }
    public Seq<Group<T>> Body { get; init; }
    public Seq<Command<T>> Actions { get; init; }

    public static Item<T> Named<TState>(TState _, T value)
        => new((StateShape.Of<T>() switch {
            StateShape.Choice { Items: var items } => items.Find(item => item.Item.Equals(value)).Map(static item => item.Name),
            StateShape.Cases { Of: var cases } => cases.Find(held => held.Shape.Type == value.GetType()).Map(static held => held.Name),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional => Option<string>.None,
        }).IfNone(() => string.Create(CultureInfo.CurrentCulture, $"{value}")));
}

public closed record ItemPicture {
    public sealed record Still(ImageSource Source) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture;

    public sealed record Live(object Identity, Func<SKSizeI, IO<SKImage>> Render) : ItemPicture;
}
