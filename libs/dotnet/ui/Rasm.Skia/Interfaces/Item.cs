using System.Globalization;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Item<T>(string Name) where T : notnull {
    internal static Option<Func<T, Key>> Identifier { get; } = StateShape.Of<T>() is StateShape.Record { Members: var members }
        ? members.Find(static member => member.Identifies).Map<Func<T, Key>>(member => item => member.Held(item).Map(Item.KeyOf).IfNone(() => Item.KeyOf(item)))
        : None;

    internal Option<Func<CultureInfo, string>> Format { get; init; }
    public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation { get; init; }
    public Seq<string> Terms { get; init; }
    public bool Pinned { get; init; }
    public bool Omitted { get; init; }
    public Option<string> Section { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<ItemPicture> Picture { get; init; }
    public Option<string> Note { get; init; }
    public Option<string> Reading { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<Field<T, bool>> On { get; init; }
    public Option<Field<T>> Value { get; init; }
    public Seq<Group<T>> Body { get; init; }
    public Seq<Command<T>> Actions { get; init; }

    public Item<T> In(CultureInfo culture) => Format.Map(format => this with { Name = format(culture) }).IfNone(this);

    public Item<TOuter> Under<TOuter>(StateScope<TOuter, T> scope) where TOuter : notnull
        => new(scope.Language.Bind(held => Format.Map(format => format(held.Culture))).IfNone(() => scope.Worded(Name))) {
            Format = Format,
            Presentation = Presentation,
            Terms = Terms.Map(scope.Worded),
            Pinned = Pinned,
            Omitted = Omitted,
            Section = Section.Map(scope.Worded),
            Icon = Icon,
            Picture = Picture,
            Note = Note.Map(scope.Worded),
            Reading = Reading,
            Progress = Progress,
            On = On.Map(on => on.Under(scope)),
            Value = Value.Map(value => value.Under(scope)),
            Body = Body.Map(group => group.Under(scope)),
            Actions = Actions.Map(action => action.Under(scope)),
        };
}

public closed record ItemPicture {
    public sealed record Still(ImageSource Source) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture {
        public Option<SKSize> Footprint { get; init; }
        public FootprintPolicy FootprintPolicy { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Live(object Identity, Func<SKSizeI, IO<ImageSource>> Render) : ItemPicture {
        public static Live Of(object identity, Func<SKSizeI, IO<SKImage>> render) => new(identity, size => render(size).Map(static image => (ImageSource)new ImageSource.Still(image)));
    }
}

public closed record Progress {
    public sealed record Waiting : Progress;

    public sealed record Running(Option<(long Done, long Total)> Work) : Progress {
        public Option<Fraction> Share
            => Work.Bind(static work => work.Total switch {
                > 0L => Fraction.Validated((float)((double)work.Done / work.Total)).ToOption(),
                _ => None,
            });
    }

    public sealed record Done : Progress;

    public sealed record Failed(Error Reason) : Progress;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Item {
    public static Item<T> Of<T>(T value) where T : notnull
        => StateShape.Of<T>().Named(value).Match(Some: static name => new Item<T>(name), None: () =>
            new Item<T>(string.Create(CultureInfo.InvariantCulture, $"{value}")) { Format = Some<Func<CultureInfo, string>>(culture => string.Create(culture, $"{value}")) });

    public static Key KeyOf(object value) => value is Key key ? key : new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{value}"));

    public static Item<T> Named<TState, T>(TState _, T value) where T : notnull => Of(value);
}
