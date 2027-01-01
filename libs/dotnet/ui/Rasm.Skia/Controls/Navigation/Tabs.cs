using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Destination(Key Key, Item<Key> Face) {
    public Option<Func<View>> Content { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Enabled { get; init; } = true;

    public Destination(Key key, Item<Key> face, Func<View> content) : this(key, face) => Content = Some(content);
}

public sealed record Tabs(Seq<Destination> Destinations, Bound<Key> Chosen) : View.Component {
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Bound<Seq<Key>>> Order { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;
    public LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;

    public override View Build(BuildContext context) {
        Seq<Destination> declared = Destinations.Distinct(static destination => destination.Key)
            .Map(destination => destination with { Face = destination.Face.In(context.Format.Culture) }).Strict();
        HashMap<Key, Destination> byKey = toHashMap(declared.Map(static destination => (destination.Key, destination)));
        Seq<Key> keys = declared.Map(static item => item.Key).Strict();
        Seq<Destination> shown = Order.Filter(_ => Ordered).Bind(static bound => bound.Value).Filter(saved => !Keyed.Same(saved, keys))
            .Map(saved => Keyed.Reordered(declared, static item => item.Key, toHashSet(saved), saved)).IfNone(declared);
        Seq<Key> enabled = shown.Choose(static item => item.Enabled ? Some(item.Key) : None).Strict();
        Option<Destination> current = Chosen.Value.Bind(byKey.Find);
        Option<Key> active = current.Map(static destination => destination.Key);
        Option<Key> panel = current.Filter(static item => item.Content.IsSome).Map<Key>(item => new Key.Path([Chosen.Key, item.Key, new Key.Named(nameof(StyleRole.Panel))]));
        Option<Bound<Seq<Key>>> order = Order.Filter(static bound => bound.Settable && bound.Refused.IsNone);
        Bound<Key> selection = Chosen with { Settable = Chosen.Settable && Chosen.Refused.IsNone };
        Interaction.Choose available = new(enabled, Keyed.Chosen(selection, static key => Some(key), static (_, key) => Some(key)));
        Interaction.Choose choice = available with {
            Pinned = toHashSet(declared.Choose(static destination => destination.Face.Pinned ? Some(destination.Key) : None)),
            Hovered = Hovered,
            Activated = Activated,
            Order = order.Map(bound => bound.Focused(items => Some(items.Filter(available.Members.Value.Contains).Distinct()),
                (items, changed) => Keyed.Reordered(items, identity, available.Members.Value, changed))),
            Ordered = Ordered,
            Removable = Removable,
        };
        bool fits = Labels != LabelPresentation.IconOnly && Labels != LabelPresentation.Labeled && declared.Exists(static destination => destination.Face.Icon.IsSome);
        View tabs = (fits
            ? new Fitted(Tablist(compact: false, items => new Flex(Axis, items) { Gap = Gap.Row }), Tablist(compact: true, Overflowed)) { Along = Axis }
            : Tablist(Labels == LabelPresentation.IconOnly, Overflowed)).Stretched(Axis);
        return current.Bind(static item => item.Content).Map(content =>
            new Flex(Axis.Cross, tabs, new Layers(content().Grown()) {
                Key = panel,
                Accessibility = new() { Role = AccessibilityRole.Group, LabelledBy = active },
            }.Grown()) { Gap = Gap.Row }.Grown()).IfNone(tabs);

        View Tablist(bool compact, Func<Seq<View>, View> container)
            => choice.Drawn(member => container(shown.Map((destination, index) => member(Tab(destination, index, compact), destination.Key)))) with {
                Style = StyleRole.TabList,
                Accessibility = new AccessibilityProperties {
                    Role = AccessibilityRole.TabList,
                    Label = Accessibility.Label,
                    Orientation = Axis,
                    ActiveDescendant = active,
                }.Describing(Chosen),
            };

        View Overflowed(Seq<View> items)
            => new Overflowing(Axis, items, hidden => Overflow(hidden, byKey, choice, context.Format.Culture)) {
                Kept = choice.Pinned.Union((active || enabled.Head || shown.Head.Map(static item => item.Key)).ToSeq()),
            };

        Flex Tab(Destination destination, int index, bool compact) {
            (Key key, Item<Key> face) = destination;
            bool selected = active == Some(key);
            Option<View> dismiss = order.Filter(_ => Removable && destination.Enabled && !face.Pinned).Map<View>(bound =>
                Buttons.Dismiss(new Key.Named(nameof(Removable)).Under(key), Readout.Words.Write(context.Format.Culture, "Item.Close", ("item", face.Name)),
                    bound.Edited(new Edit<Seq<Key>>(EditPhase.Commit, held => held.Filter(item => item != key)) { Value = keys })));
            return new(PhysicalAxis.Horizontal, face.Lined(TypeRole.Label, compact, sectioned: true).Cons(destination.Actions + dismiss.ToSeq())) {
                Style = new(StyleRole.Tab) { States = face.Marks },
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Some(face.Name).Filter(_ => compact && face.Icon.IsSome) || face.Note) },
                Accessibility = new() {
                    Role = AccessibilityRole.Tab,
                    Label = face.Name,
                    Help = face.Note,
                    PositionInSet = index + 1, SetSize = shown.Count, Selected = selected,
                    Controls = selected ? panel : None,
                },
            };
        }
    }

    internal static View Overflow(Seq<Key> hidden, HashMap<Key, Destination> byKey, Interaction.Choose choose, CultureInfo culture)
        => Overflow(() => {
            Seq<Destination> items = hidden.Choose(byKey.Find).Strict();
            return (choose with { Keys = items.Filter(static item => item.Enabled).Map(static item => item.Key).Strict() }).Drawn(member =>
                new Flex(PhysicalAxis.Vertical, items.Map(item => member(item.Face.Lined(TypeRole.Label, sectioned: true) with {
                    Width = Sizing.Fill,
                    Style = ElementStyle.None with { States = item.Face.Marks },
                    Accessibility = new() { Role = AccessibilityRole.MenuItem, Label = item.Face.Name, Help = item.Face.Note },
                }, item.Key))) {
                    Style = StyleRole.Menu,
                    Accessibility = new() { Role = AccessibilityRole.Menu },
                });
        }, culture);

    internal static Opening Overflow(Func<View> menu, CultureInfo culture)
        => new(new Layers(new Layers { Style = StyleRole.Overflow }) {
            Style = StyleRole.Button,
            Accessibility = new() {
                Role = AccessibilityRole.PopUpButton,
                Label = Readout.Words.Write(culture, "More"),
            },
        }, menu) { Key = Slots.Overflow };
}
