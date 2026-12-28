using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ItemViews<T>(CollectionView<T> Collection, CollectionRows<T> Rows, OutlineRow<CollectionItem<T>> Row, CultureInfo Culture) where T : notnull {
    internal Item<T> Face => Row.Item.Face;

    internal Snapshot<T> Held { get; } = Collection.SnapshotOf([(Row.Item.Item, Row.Path)]);

    internal Key Label { get; } = Row.Key.Caption();

    internal Option<View> Picture => Face.Picture.Map(static picture => LivePicture.Pictured(picture));

    internal Option<View> Toggle => Face.On.Map(on => Form.Control(on, Held).LabelledBy(Label));

    internal Option<View> Value => Face.Value.Map(value => Form.Control(value, Held).LabelledBy(Label));

    internal Option<View> Reading => Caption(Face.Reading, TypeRole.Value);

    internal Option<View> Note
        => Row.Item.Match.Bind(match => match.Explained(Collection.Asked, Culture, fact => Collection.Followed.Filter(_ => fact.Place.IsSome).Map(follow => follow(Row.Item.Item, fact))))
            || Caption(Face.Note, TypeRole.Note);

    internal Option<string> Help => Row.Item.Match.Map(match => match.Said(Culture)) || Face.Note;

    internal Option<View> Work => Face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Track = ValueTrack.Ring });

    internal Option<View> Body
        => Face.Body.IsEmpty ? None : Some<View>(new Form<T>(Held, Face.Body));

    internal Option<View> Removal
        => Collection.Removing(Row).Map<View>(remove => Buttons.Dismiss(new Key.Named(nameof(Removal)).Under(Row.Key), Readout.Words.Write(Culture, "Item.Remove", ("item", Face.Name)), remove));

    internal Seq<Command<Unit>> Menu => Face.Actions.IsEmpty ? [] : Toolbar<T>.Listed(Face.Actions, Collection.Targets(Rows, Row));

    internal View Name(int lines = 1) {
        View written = new View.Text(Collection.Asked.Marked(Face.Name, Culture)) { Key = Label, Role = TypeRole.Label, MaxLines = lines };
        return Collection.Renamed.Map(rename => TextField.Inline(written, new Bound<string>(Row.Key, Face.Name, Some(Face.Name), edit => rename(Row.Item.Item, edit)) {
            Settable = true,
            Format = Collection.Format,
        })).IfNone(written);
    }

    internal Option<View> Actions(bool primary = false)
        => Face.Actions.Filter(action => !primary || action.Emphasis == Emphasis.Primary).Strict() switch {
            { IsEmpty: true } => None,
            var actions => Some<View>(new View.Layers(Toolbar<T>.Horizontal(actions, Held)) { Style = StyleRole.Actions }),
        };

    internal HashSet<StyleState> Marks
        => (Face.Omitted, Face.Progress.Exists(static progress => progress is Progress.Failed)) switch {
            (true, true) => [StyleState.Muted, StyleState.Refused],
            (true, false) => [StyleState.Muted],
            (false, true) => [StyleState.Refused],
            (false, false) => [],
        };

    private static Option<View> Caption(Option<string> text, TypeRole role)
        => text.Map<View>(value => new View.Text(value) { Role = role, MaxLines = 1, Style = StyleRole.Caption });

    // --- [FACES]

    internal View Faced(Option<BoxSizing> thumbnail = default)
        => Face.Presentation.Map(draw => draw((Name(), Picture, Toggle, Value)))
            .IfNone(() => (from size in thumbnail
                           from picture in Picture
                           select Proof(size, picture))
                .IfNone(() => new View.Flex(PhysicalAxis.Horizontal, [
                    .. Face.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                    .. Picture.ToSeq(),
                    Name(),
                    .. Note.ToSeq(),
                    .. Reading.ToSeq(),
                    .. Toggle.ToSeq(),
                ]) { Align = UnitPoint.Leading }));

    private View.Flex Proof(BoxSizing size, View picture)
        => new View.Flex(PhysicalAxis.Horizontal,
            new View.Layers(picture.Grown().Cons((Row.Item.Match.Map(static match => match.Meter) || Face.Progress.Bind(Edge)).ToSeq())) {
                Align = UnitPoint.BottomLeading,
                BoxSizing = size,
                Style = StyleRole.Well,
            },
            new View.Flex(PhysicalAxis.Horizontal, Toggle.ToSeq().Add(new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Horizontal, Name().Stretched(PhysicalAxis.Horizontal).Cons(Reading.ToSeq())) { Align = UnitPoint.Leading }
                    .Stretched(PhysicalAxis.Horizontal),
                new View.Flex(PhysicalAxis.Horizontal, Value.ToSeq() + Note.ToSeq()) { Align = UnitPoint.Leading }
                    .Stretched(PhysicalAxis.Horizontal),
                .. Actions(primary: true).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal))) { Align = UnitPoint.Start }.Stretched(PhysicalAxis.Horizontal)) {
            Align = UnitPoint.Leading,
        };

    private static Option<View> Edge(Progress progress)
        => progress switch {
            Progress.Running running => running.Share.Map(static share => ValueTrack.Bar.Filled(share, StyleRole.Span)),
            Progress.Failed => Some(ValueTrack.Bar.Filled(Fraction.MaxValue, StyleRole.Span, [StyleState.Refused])),
            Progress.Waiting or Progress.Done => None,
        };
}

internal sealed record Card<T>(CollectionView<T> Collection, CollectionRows<T> Rows, OutlineRow<CollectionItem<T>> Row) where T : notnull {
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
        Option<Shortcut> shortcut = Rows.ByKey.Find(Row.Key).Filter(entry => Collection is { Disabled: false, Numbered: true } && entry.Index < 9)
            .Map<Shortcut>(static entry => new Shortcut.Pressed(ConsoleKey.D1 + entry.Index) { Modifiers = KeyModifiers.None });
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
            Accessibility = Row.Placed(hierarchical: false, Collection.Selected.Contains(Row.Key)) with {
                Role = AccessibilityRole.ListItem,
                Label = item.Face.Name,
                Help = item.Help,
                Shortcut = shortcut,
            },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ItemFaces {
    extension<T>(Item<T> item) where T : notnull {
        [Description("The item on one line, as a tab, a crumb or a choice shows it. Compact, its icon stands for it")]
        internal View.Flex Lined(TypeRole role, bool compact = false, bool sectioned = false)
            => new(PhysicalAxis.Horizontal, [
                .. item.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                .. item.Section.Filter(_ => sectioned && !compact).Map<View>(static section => new View.Text(section) { Role = TypeRole.Note }).ToSeq(),
                .. compact && item.Icon.IsSome ? [] : Seq<View>(new View.Text(item.Name) { Role = role, MaxLines = 1 }),
                .. item.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Track = ValueTrack.Ring }).ToSeq(),
                .. item.Note.Filter(_ => !compact).Map<View>(static note => new View.Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq(),
            ]) { Align = UnitPoint.Center };
    }

    extension(Interaction.Choose choose) {
        [Description("Items side by side as the parts of one control, or below one another with a check mark each")]
        internal View Segmented(PhysicalAxis axis, string name, Seq<(Key Key, View Face)> offered, Option<Behavior> behavior = default)
            => choose.Drawn(member => new View.Flex(axis, offered.Map((row, index) => member(choose.Offered(axis == PhysicalAxis.Horizontal
                ? row.Face with {
                    Style = StyleRole.Button,
                    BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / offered.Count)) },
                }
                : new View.Flex(PhysicalAxis.Horizontal,
                    new View.Layers { Style = new(StyleRole.Checkmark) { States = choose.Current.Holds(row.Key) ? [StyleState.Chosen] : [] } }, row.Face) {
                    Align = UnitPoint.Center,
                    Accessibility = row.Face.Accessibility,
                }, row.Key, index), row.Key))) {
                Gap = Gap.Row,
                Style = axis == PhysicalAxis.Horizontal && !offered.IsEmpty ? new(StyleRole.Segment) : ElementStyle.None,
                Behavior = behavior.IfNone(Behavior.None),
                Accessibility = new() { Label = name, Orientation = axis },
            });

        [Description("Says of an item whether it is chosen, and which of how many it is")]
        internal View Offered(View face, Key key, int index)
            => face with {
                Accessibility = face.Accessibility with {
                    Role = choose.Toggles ? Some(AccessibilityRole.CheckBox) : None,
                    PositionInSet = index + 1,
                    SetSize = choose.Keys.Count,
                    Selected = choose.Current.Holds(key),
                },
            };
    }
}
