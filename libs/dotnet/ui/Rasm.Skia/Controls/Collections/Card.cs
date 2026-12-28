using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Card<T>(CollectionView<T> Collection, CollectionRows<T> Rows, OutlineRow<CollectionItem<T>> Row, int Index) where T : notnull {
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));

    internal BoxSizing BoxSizing { get; init; } = BoxSizing.Content;
    internal ElementStyle Style { get; init; } = StyleRole.Card;
    internal Option<View> Picture { get; init; }
    internal Option<SKSize> Footprint { get; init; }
    internal Option<FootprintPolicy> Policy { get; init; }
    internal Option<ElementStyle> Caption { get; init; }
    internal UnitPoint Align { get; init; } = UnitPoint.Bottom;
    internal bool Named { get; init; } = true;
    internal bool Valued { get; init; } = true;
    internal bool Offers { get; init; } = true;
    internal bool Opens { get; init; } = true;

    internal View Drawn(CultureInfo culture) {
        ItemViews<T> item = new(Collection, Rows, Row, culture);
        Option<Shortcut> shortcut = Collection is { Disabled: false, Numbered: true } && Index is >= 0 and < 9
            ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + Index) { Modifiers = KeyModifiers.None }) : None;
        return new View.Layers([
            (Picture || item.Face.Picture.Map(picture => LivePicture.Pictured(picture, Footprint, Policy)))
                .IfNone(static () => new View.Layers { Style = StyleRole.Well }).Grown(),
            new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. shortcut.Map(static key => CommandAppearance.Badge(key.Spelled)).ToSeq(),
                    .. item.Face.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                    .. Named ? Seq(item.Name()) : [],
                    .. item.Reading.ToSeq(),
                    .. item.Work.ToSeq(),
                    .. item.Toggle.Filter(_ => Valued).ToSeq(),
                ]) { Align = UnitPoint.Leading },
                .. item.Note.Filter(_ => Named).ToSeq(),
                .. item.Value.Filter(_ => Valued).ToSeq(),
                .. item.Body.Filter(_ => Opens).ToSeq(),
                .. Offers ? item.Actions().ToSeq() : [],
            ]) {
                Key = Caption.Map(static _ => s_caption),
                Style = Caption.IfNone(static () => new ElementStyle(StyleRole.OverlayCaption)),
                Align = Align,
            }.Grown(),
            .. Row.Item.Match.Map(static match => match.Meter).ToSeq(),
        ]) {
            BoxSizing = BoxSizing,
            Style = Style,
            Behavior = Behavior.None with { Menu = item.Menu },
            Spoken = Accessible.Derived with {
                Role = AccessRole.ListItem,
                Label = item.Face.Name,
                Help = item.Help,
                Shortcut = shortcut,
                Collection = Row.Access(hierarchical: false, Collection.Selected.Contains(Row.Key)),
            },
        };
    }
}
