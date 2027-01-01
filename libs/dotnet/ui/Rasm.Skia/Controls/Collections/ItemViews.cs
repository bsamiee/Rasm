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

internal sealed class ItemViews<T>(CollectionView<T> collection, CollectionRows<T> rows, OutlineRow<CollectionItem<T>> row) where T : notnull {
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));

    private Snapshot<T> Held => field ??= collection.Targets(row);
    private Key Label => field ??= row.Key.Caption();

    internal Item<T> Face => row.Item.Face;
    internal Option<View> Pictured(Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default) => Face.Picture.Map(picture => LivePicture.Pictured(picture, footprint, policy));
    internal Option<View> Toggle => Face.On.Map(on => Form.Control(on, Held).LabelledBy(Label));
    internal Option<View> Value => Face.Value.Map(value => Form.Control(value, Held).LabelledBy(Label));
    private Option<View> Reading => Caption(Face.Reading, TypeRole.Value);

    internal Option<View> Note
        => row.Item.Match.Bind(match => match.Explained(collection.Asked, collection.Format.Culture, fact => collection.Followed.Filter(_ => fact.Place.IsSome).Map(follow => follow(row.Item.Value, fact))))
            || Caption(Face.Note, TypeRole.Note);

    internal Option<string> Help => row.Item.Match.Map(match => match.Said(collection.Format.Culture)) || Face.Note;
    internal Option<View> Work => Face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Track = ValueTrack.Ring });
    internal Seq<Command<Unit>> Menu => Face.Actions.IsEmpty ? [] : Toolbar<T>.Listed(Face.Actions, collection.Targets(row, rows));

    internal Option<View> Body
        => Face.Body.IsEmpty ? None : Some<View>(new Form<T>(Held, Face.Body));

    internal Option<View> Removal
        => collection.Removing(row).Map<View>(remove => Buttons.Dismiss(new Key.Named(nameof(Removal)).Under(row.Key), Readout.Words.Write(collection.Format.Culture, "Item.Remove", ("item", Face.Name)), remove));

    internal View Name(int lines = 1)
        => Written(row.Key, Face.Name, Face.Name, collection.Renamed, new View.Text(collection.Asked.Marked(Face.Name, collection.Format.Culture)) { Key = Label, Role = TypeRole.Label, MaxLines = lines });

    internal View Cell(Column<T> column)
        => (column.Cell.Map(cell => cell(row.Item.Value))
            || column.Field.Map(field => Form.Control(field, Held))
            || column.Text.Map(text => text(row.Item.Value)).Map(value => Written(column.Key, column.Name, value, column.Renamed,
                new View.Text(collection.Asked.Marked(value, collection.Format.Culture)) { MaxLines = 1 })))
            .IfNone(View.Empty);

    private View Written(Key key, string name, string value, Option<Func<T, Edit<string>, IO<Unit>>> renamed, View written)
        => renamed.Map(rename => TextField.Inline(written, new Bound<string>(key, name, Some(value), edit => rename(row.Item.Value, edit)) {
            Settable = true,
            Format = collection.Format,
        })).IfNone(written);

    internal Option<View> Actions(bool primary = false)
        => Face.Actions.Filter(action => !primary || action.Emphasis == Emphasis.Primary).Strict() switch {
            { IsEmpty: true } => None,
            var actions => Some<View>(new View.Layers(Toolbar<T>.Horizontal(actions, Held)) { Style = StyleRole.Actions }),
        };

    internal View Faced(Option<BoxSizing> thumbnail = default)
        => Face.Presentation.Map(draw => draw((Name(), Pictured(), Toggle, Value)))
            .IfNone(() => (from size in thumbnail
                           from picture in Pictured()
                           select Proof(size, picture))
                .IfNone(() => new View.Flex(PhysicalAxis.Horizontal, [
                    .. Face.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                    .. Pictured().ToSeq(),
                    Name(),
                    .. Note.ToSeq(),
                    .. Reading.ToSeq(),
                    .. Toggle.ToSeq(),
                ]) { Align = UnitPoint.Leading }));

    private View.Flex Proof(BoxSizing size, View picture)
        => new(PhysicalAxis.Horizontal,
            new View.Layers(picture.Grown().Cons((row.Item.Match.Map(static match => match.Meter) || Face.Progress.Bind(Edge)).ToSeq())) {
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

    private static Option<View> Caption(Option<string> text, TypeRole role)
        => text.Map<View>(value => new View.Text(value) { Role = role, MaxLines = 1, Style = StyleRole.Caption });

    internal View Tile(Option<View> picture, UnitPoint align, bool captioned = true, Option<ElementStyle> overlay = default)
        => captioned ? Card(picture, Name(), Toggle, Note.ToSeq() + Value.ToSeq() + Body.ToSeq() + (overlay.IsNone ? Actions().ToSeq() : []), overlay, align)
            : Card(picture, None, None, Body.ToSeq(), align: align);

    internal View Card(Option<View> picture, Option<View> name, Option<View> toggle, Seq<View> details, Option<ElementStyle> caption = default, Option<UnitPoint> align = default) {
        Option<Shortcut> shortcut = collection is { Disabled: false, Numbered: true }
            ? rows.ByKey.Find(row.Key).Filter(static entry => entry.Index <= ConsoleKey.D9 - ConsoleKey.D1)
                .Map<Shortcut>(static entry => new Shortcut.Pressed(ConsoleKey.D1 + entry.Index) { Modifiers = KeyModifiers.None })
            : None;
        return new View.Layers([
            picture.IfNone(static () => new View.Layers { Style = StyleRole.Well }).Grown(),
            new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Horizontal, [
                    .. shortcut.Map(key => CommandAppearance.Badge(key.Spell(culture: collection.Format.Culture))).ToSeq(),
                    .. Face.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                    .. name.ToSeq(),
                    .. Reading.ToSeq(),
                    .. Work.ToSeq(),
                    .. toggle.ToSeq(),
                ]) { Align = UnitPoint.Leading },
                .. details,
            ]) {
                Key = caption.Map(static _ => s_caption),
                Style = caption.IfNone(static () => new ElementStyle(StyleRole.OverlayCaption)),
                Align = align.IfNone(UnitPoint.Bottom),
            }.Grown(),
            .. row.Item.Match.Map(static match => match.Meter).ToSeq(),
        ]) {
            Style = new(StyleRole.Card) { States = Face.Marks },
            Behavior = Behavior.None with { Menu = Menu },
            Accessibility = row.Placed(hierarchical: false, collection.Selected.Contains(row.Key)) with {
                Role = AccessibilityRole.ListItem,
                Label = Face.Name,
                Help = Help,
                Shortcut = shortcut,
            },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ItemFaces {
    extension<T>(Item<T> item) where T : notnull {
        internal HashSet<StyleState> Marks => [
            .. item.Omitted ? Seq(StyleState.Muted) : [],
            .. item.Progress.Exists(static progress => progress is Progress.Failed) ? Seq(StyleState.Refused) : [],
        ];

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
