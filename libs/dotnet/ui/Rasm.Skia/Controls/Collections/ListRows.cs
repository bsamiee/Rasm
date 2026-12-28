using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ListRows<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Arrangement.List List) where T : notnull {
    internal View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Interaction.Choose choose = Collection.Chooser(Rows) with {
            Reveal = List.ScrollChosenIntoView,
            Toggles = List.ExpandSelection || Collection.ToggleOnPress,
            Highlighted = toHashSet(Collection.Hover.ToSeq()),
        };
        float extent = (List.RowHeight.Definite(context.Theme) || List.Thumbnail.Bind(thumb => thumb.Height.Definite(context.Theme))).IfNone(context.Theme.Control);
        Option<View> addition = Collection.Addition(culture);
        View content = choose.Drawn(List.RowHeight.Stretches ? Shared : Windowed) with {
            Behavior = Collection.Transfers(choose, ownsChoice: true),
            Spoken = Collection.CollectionSpeech(choose, Collection.Hierarchical ? AccessRole.Tree : AccessRole.List, PhysicalAxis.Vertical),
        };
        View scroll = new View.Scroll(PhysicalAxis.Vertical, content) {
            KeepsEnd = Collection.Follows,
            BoxSizing = new BoxSizing(Sizing.Fill, List.Height),
            Style = new(StyleRole.Flex) { States = List.Compact ? [StyleState.Compact] : [] },
        };
        return List.Height is Sizing.Fixed ? scroll : Resized(scroll, Rows.Rows.Count * extent, culture);

        View Shared(Func<View, Key, View> member)
            => new View.Flex(PhysicalAxis.Vertical, Rows.Sections.Bind(section => section.Name.Map(name => CollectionRows<T>.Heading(name, section.Rows[0].Key, section.Rows.Count, culture)).ToSeq().Add(
                new View.Flex(PhysicalAxis.Vertical, section.Rows.Map(row => Seq(member(Element(row, culture), row.Key)))
                    .Intersperse(List.Separators ? Seq(View.Divider(PhysicalAxis.Vertical)) : []).Flatten()) {
                    Gap = Gap.Row,
                    BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Grow(Factor.Clamped(section.Rows.Count))),
                })) + addition.ToSeq()) {
                Gap = Gap.Row,
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            };

        View Windowed(Func<View, Key, View> member)
            => Rows.Windowed(addition, culture, (row, last) => member(Element(row, culture, separated: List.Separators && !last), row.Key),
                (row, _) => Unfolded(row.Key) ? extent + row.Item.Face.Body.Count * context.Theme.Control * 2f : extent, extent) with {
                Anchor = List.ScrollChosenIntoView ? Selection.Of(Collection.Chosen).Lead : None,
            };
    }

    private bool Unfolded(Key key) => List.ExpandSelection ? Collection.Selected.Contains(key) : Collection.Opened(key);

    private View Resized(View list, float full, CultureInfo culture)
        => (from layout in Collection.Layout
            let key = Collection.Unfolding(new Key.Named(nameof(SessionLayout.Sized)))
            let sizes = layout.Sized(key)
            from range in AxisRange.Validated(full, 0f).ToOption()
            let length = sizes.Value.Bind(held => held.Find(key))
            select (View)new View.Flex(PhysicalAxis.Vertical,
                length.Bind(static held => StyleLength.Validated(held).ToOption())
                    .Map(held => list with { BoxSizing = list.BoxSizing with { Height = new Sizing.Fixed(held) } }).IfNone(list),
                new ResizeHandle(sizes, key, length.IfNone(full), new PlotPlane.Track(PhysicalAxis.Vertical, range)) {
                    Name = Readout.Words.Write(culture, "Item.Resize", ("item", Collection.Items.Name)),
                    Rest = Some(full),
                    Face = new View.Layers { Style = StyleRole.Grip }.Stretched(PhysicalAxis.Horizontal),
                    BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new StyleLength { Icons = 1f })),
                }) {
                BoxSizing = list.BoxSizing,
            }).IfNone(list);

    // --- [ROWS]

    private View.Flex Element(OutlineRow<CollectionItem<T>> row, CultureInfo culture, bool separated = false) {
        ItemViews<T> item = new(Collection, Rows, row, culture);
        bool hierarchical = Collection.Hierarchical;
        bool open = Unfolded(row.Key);
        Option<BoxSizing> thumbnail = List.Thumbnail.Filter(_ => item.Face.Picture.IsSome);
        bool bodied = !item.Face.Body.IsEmpty && (!hierarchical || row.Disclosure == DisclosureState.Leaf);
        DisclosureState disclosure = bodied ? DisclosureState.Of(open) : row.Disclosure;
        View line = new View.Flex(PhysicalAxis.Horizontal, [
            .. hierarchical || bodied ? (row with { Disclosure = disclosure }).Indented(
                key => hierarchical && !Collection.Asked.Terms.IsEmpty && row.Disclosure == DisclosureState.Open ? None : Toggled(key), item.Face.Name) : [],
            Faced(item, thumbnail),
            .. row.Item.Index.Section.Filter(_ => hierarchical).Map<View>(static section => new View.Text(section) { Role = TypeRole.Note }).ToSeq(),
            .. row.Count(culture).ToSeq(),
            .. item.Face.Presentation.IsSome || thumbnail.IsSome ? [] : item.Work.ToSeq() + item.Value.ToSeq() + item.Actions().Filter(_ => !List.ExpandSelection).ToSeq(),
            .. item.Removal.ToSeq(),
        ]) {
            Align = UnitPoint.Leading,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
        return new(PhysicalAxis.Vertical, [
            line,
            .. item.Body.Filter(_ => open).ToSeq(),
            .. separated ? Seq(View.Divider(PhysicalAxis.Vertical)) : [],
        ]) {
            BoxSizing = new BoxSizing(Sizing.Fill, List.RowHeight) { Sticks = row.Disclosure.Expanded.Map(static _ => PhysicalAxis.Vertical) },
            Style = ElementStyle.None with { States = item.Marks },
            Behavior = Behavior.None with { Menu = item.Menu },
            Spoken = Accessible.Derived with {
                Role = hierarchical ? AccessRole.TreeItem : AccessRole.ListItem,
                Label = item.Face.Name,
                Help = row.Item.Match.Map(match => match.Said(culture)),
                Expanded = disclosure.Expanded,
                Collection = row.Access(hierarchical, Collection.Selected.Contains(row.Key)),
            },
        };
    }

    private Option<IO<Unit>> Toggled(Key key)
        => List.ExpandSelection
            ? Collection.Chosen.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Edited(new Edit<Selection>(EditPhase.Commit,
                selection => selection.Pressed(Rows.Keys, key, KeyModifiers.Primary, clicked: true))))
            : Collection.Toggling(key);

    // --- [FACES]

    internal static View Faced(ItemViews<T> item, Option<BoxSizing> thumbnail = default) {
        Item<T> face = item.Face;
        return face.Presentation.Map(draw => draw((item.Name(), item.Picture, item.Toggle, item.Value)))
            .IfNone(() => (from size in thumbnail
                           from picture in item.Picture
                           select Proof(item, size, picture))
                .IfNone(() => new View.Flex(PhysicalAxis.Horizontal, [
                    .. face.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
                    .. item.Picture.ToSeq(),
                    item.Name(),
                    .. item.Note.ToSeq(),
                    .. item.Reading.ToSeq(),
                    .. item.Toggle.ToSeq(),
                ]) {
                    Align = UnitPoint.Leading,
                }));
    }

    private static View Proof(ItemViews<T> item, BoxSizing size, View picture)
        => new View.Flex(PhysicalAxis.Horizontal,
            new View.Layers(picture.Grown().Cons((item.Row.Item.Match.Map(static match => match.Meter) || item.Face.Progress.Bind(Edge)).ToSeq())) {
                Align = UnitPoint.BottomLeading,
                BoxSizing = size,
                Style = StyleRole.Well,
            },
            new View.Flex(PhysicalAxis.Horizontal, item.Toggle.ToSeq().Add(new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Horizontal, item.Name().Stretched(PhysicalAxis.Horizontal).Cons(item.Reading.ToSeq())) { Align = UnitPoint.Leading }
                    .Stretched(PhysicalAxis.Horizontal),
                new View.Flex(PhysicalAxis.Horizontal, item.Value.ToSeq() + item.Note.ToSeq()) { Align = UnitPoint.Leading }
                    .Stretched(PhysicalAxis.Horizontal),
                .. item.Actions(primary: true).ToSeq(),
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
