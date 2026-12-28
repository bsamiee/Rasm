using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Destination(Key Key, Item<Key> Face) {
    public Destination(Key key, Item<Key> face, Func<View> content) : this(key, face) => Content = Some(content);

    public Option<Func<View>> Content { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Enabled { get; init; } = true;
}

public sealed record Tabs(Seq<Destination> Destinations, Bound<Key> Chosen) : View.Component {
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Bound<Seq<Key>>> Order { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;
    [Description("Adaptive shows icons alone once the names no longer fit")]
    public LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;

    public override View Build(BuildContext context) {
        Seq<Destination> shown = toSeq(Destinations.DistinctBy(static destination => destination.Key))
            .Map(destination => destination with { Face = destination.Face.In(context.Format.Culture) }).Strict();
        HashMap<Key, Destination> byKey = Keyed.Index(shown.Map(static destination => (destination.Key, destination)));
        Seq<Key> enabled = shown.Filter(static destination => destination.Enabled).Map(static destination => destination.Key).Strict();
        HashSet<Key> selectable = toHashSet(enabled);
        Option<Key> active = Chosen.Value.Filter(byKey.ContainsKey);
        Key panel = new Key.Named(nameof(StyleRole.Panel)).Under(Chosen.Key);
        Interaction.Choose choice = new(enabled, Keyed.Chosen(Chosen, static key => Some(key), static (_, key) => Some(key))) {
            Pinned = toHashSet(enabled.Filter(key => byKey[key].Face.Pinned)),
            Hovered = Hovered,
            Activated = Activated,
            Order = Order.Map(order => order.Focused(items => Some(items.Filter(selectable.Contains)),
                (items, changed) => Keyed.Reordered(items, identity, selectable, changed))),
            Ordered = Ordered,
            Removable = Removable,
        };
        bool fits = Labels != LabelPresentation.IconOnly && Labels != LabelPresentation.Labeled && shown.Exists(static destination => destination.Face.Icon.IsSome);
        View tabs = (fits
            ? new Fitted(Tablist(compact: false, items => new Flex(Axis, items) { Gap = Gap.Row }), Tablist(compact: true, Overflowed))
            : Tablist(Labels == LabelPresentation.IconOnly, Overflowed)).Stretched(Axis);
        return (from key in active
                from content in byKey[key].Content
                select new Flex(Axis.Cross, tabs, new Layers(content().Grown()) {
                    Key = panel,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = Some(key) },
                }.Grown()) { Gap = Gap.Row }.Grown()).IfNone(tabs);

        View Tablist(bool compact, Func<Seq<View>, View> container)
            => choice.Drawn(member => container(shown.Map((destination, index) => member(Tab(destination, index, compact), destination.Key)))) with {
                Style = StyleRole.TabList,
                Spoken = Accessible.Derived with {
                    Role = AccessRole.TabList,
                    Orientation = Axis,
                    Relations = active.Map(static key => new AccessRelations { ActiveDescendant = Some(key) }),
                },
            };

        View Overflowed(Seq<View> items)
            => new Overflowing(Axis, items, hidden => Overflow(hidden, choice with { Keys = hidden.Filter(selectable.Contains) }, key => Faced(byKey[key].Face), context.Format.Culture)) {
                Kept = toHashSet((active || shown.Head.Map(static destination => destination.Key)).ToSeq()),
            };

        Flex Tab(Destination destination, int index, bool compact) {
            (Key key, Item<Key> face) = destination;
            bool selected = active == Some(key);
            return new(PhysicalAxis.Horizontal, Faced(face, compact).Cons(destination.Actions + Order.Filter(order => Removable && order.Settable && selectable.Contains(key) && !face.Pinned)
                .Map(order => Buttons.Dismiss(new Key.Named(nameof(Removable)).Under(key), Readout.Words.Write(context.Format.Culture, "Item.Close", ("item", face.Name)),
                    order.Edited(new Edit<Seq<Key>>(EditPhase.Commit, held => held.Filter(item => item != key)) { Value = shown.Map(static held => held.Key).Strict() }))).ToSeq())) {
                Style = StyleRole.Tab,
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Some(face.Name).Filter(_ => compact && face.Icon.IsSome)) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Tab,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = shown.Count, Selected = selected },
                    Relations = destination.Content.IsSome && selected ? Some(new AccessRelations { Controls = Some(panel) }) : None,
                },
            };
        }
    }

    internal static Flex Faced(Item<Key> face, bool compact = false)
        => new(PhysicalAxis.Horizontal, face.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq()
            + (compact ? [] : face.Section.Map<View>(static section => new Text(section) { Role = TypeRole.Note }).ToSeq())
            + (compact && face.Icon.IsSome ? [] : Seq<View>(new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 }))
            + face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Track = ValueTrack.Ring }).ToSeq()
            + (compact ? [] : face.Note.Map<View>(static note => new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq())) { Align = UnitPoint.Center };

    internal static View Overflow(Seq<Key> hidden, Interaction.Choose choose, Func<Key, View> row, CultureInfo culture)
        => Overflow(() => choose.Drawn(member =>
            new Flex(PhysicalAxis.Vertical, hidden.Map(key => {
                View face = row(key);
                return member(face with {
                    Spoken = face.Spoken with { Role = AccessRole.MenuItem },
                }, key);
            })) {
                Style = StyleRole.Menu,
                Spoken = Accessible.Derived with { Role = AccessRole.Menu },
            }), culture);

    internal static Opening Overflow(Func<View> menu, CultureInfo culture)
        => new(new Layers(new Layers { Style = StyleRole.Overflow }) {
            Style = StyleRole.Button,
            Spoken = Accessible.Derived with {
                Role = AccessRole.PopUpButton,
                Label = Readout.Words.Write(culture, "More"),
            },
        }, new Lazy<View>(menu)) { Key = Slots.Overflow };

    internal static View Overflow(Func<View> menu)
        => new Adaptive(context => Overflow(menu, context.Format.Culture) with { Key = None }) { Key = Slots.Overflow };
}
