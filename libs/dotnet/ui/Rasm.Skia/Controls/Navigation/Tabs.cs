using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Tabs(Seq<Key> Keys, Func<Key, Item<Key>> Face, Bound<Key> Chosen) : View.Component {
    public Func<Key, bool> Enabled { get; init; } = static _ => true;
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Func<Key, View>> Content { get; init; }
    public Option<Bound<Seq<Key>>> Order { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;

    public override View Drawn(Context context) {
        Seq<Key> keys = Keys.Distinct().Strict();
        HashMap<Key, Item<Key>> faces = Keyed.Index(keys.Map(key => (key, Face(key).In(context.Format.Culture))));
        Seq<Key> enabled = keys.Filter(Enabled).Strict();
        HashSet<Key> selectable = toHashSet(enabled);
        Option<Key> active = Chosen.Value.Filter(faces.ContainsKey);
        Key panel = new Key.Named(nameof(StyleRole.Panel)).Under(Chosen.Key);
        Part.Choose choice = new(enabled, Keyed.Chosen(Chosen, static key => Some(key), static (_, key) => Some(key))) {
            Pinned = toHashSet(enabled.Filter(key => faces[key].Pinned)),
            Hovered = Hovered,
            Activated = Activated,
            Order = Order.Map(order => order.Focused(items => Some(items.Filter(selectable.Contains)),
                (items, changed) => Keyed.Reordered(items, identity, selectable, changed))),
            Ordered = Ordered,
            Removable = Removable,
        };
        View tabs = (faces.Values.Any(static face => face.Icon.IsSome)
            ? new Fitted(Tablist(face => Faced(face), items => new Flex(Axis, items) { Gap = Gap.Row }), Tablist(face => Faced(face, compact: true), Overflowed))
            : Tablist(face => Faced(face), Overflowed)).Stretched(Axis);
        return (from content in Content
                from key in active
                select new Flex(Axis.Cross, tabs, new Layers(content(key).Grown()) {
                    Key = panel,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = Some(key) },
                }.Grown()) { Gap = Gap.Row }.Grown()).IfNone(tabs);

        View Tablist(Func<Item<Key>, View> draw, Func<Seq<View>, View> container)
            => choice.Drawn(member => container(keys.Map((key, index) => member(Tab(key, index, faces[key], draw), key)))) with {
                Style = new(StyleRole.TabList),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.TabList,
                    Orientation = Axis,
                    Relations = active.Map(static key => new AccessRelations { ActiveDescendant = Some(key) }),
                },
            };

        View Overflowed(Seq<View> items)
            => new Overflowing(Axis, items, hidden => Overflow(hidden, choice with { Keys = hidden.Filter(selectable.Contains) }, key => Faced(faces[key]), context.Format.Culture)) {
                Kept = toHashSet((active || keys.Head).ToSeq()),
            };

        Flex Tab(Key key, int index, Item<Key> face, Func<Item<Key>, View> draw) {
            bool selected = active == Some(key);
            return new(PhysicalAxis.Horizontal, draw(face).Cons(Order.Filter(order => Removable && order.Settable && selectable.Contains(key) && !face.Pinned)
                .Map(order => Form.Dismiss(new Key.Named(nameof(Removable)).Under(key), Reading.Words.Write(context.Format.Culture, "Item.Close", ("item", face.Name)),
                    order.Edited(new Edit<Seq<Key>>(EditPhase.Commit, held => held.Filter(item => item != key)) { Value = keys }))).ToSeq())) {
                Style = new(StyleRole.Tab),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Tab,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = keys.Count, Selected = selected },
                    Relations = Content.IsSome && selected ? Some(new AccessRelations { Controls = Some(panel) }) : None,
                },
            };
        }
    }

    internal static Flex Faced(Item<Key> face, bool compact = false)
        => new(PhysicalAxis.Horizontal, face.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq()
            + (compact ? [] : face.Section.Map<View>(static section => new Text(section) { Role = TypeRole.Note }).ToSeq())
            + (compact && face.Icon.IsSome ? [] : Seq<View>(new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 }))
            + face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + (compact ? [] : face.Note.Map<View>(static note => new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq())) { Align = UnitPoint.Center };

    internal static View Overflow(Seq<Key> hidden, Part.Choose choose, Func<Key, View> row, CultureInfo culture)
        => Overflow(() => choose.Drawn(member =>
            new Flex(PhysicalAxis.Vertical, hidden.Map(key => {
                View face = row(key);
                return member(face with {
                    Spoken = face.Spoken with { Role = AccessRole.MenuItem },
                }, key);
            })) {
                Style = new(StyleRole.Menu),
                Spoken = Accessible.Derived with { Role = AccessRole.Menu },
            }), culture);

    internal static Opening Overflow(Func<View> menu, CultureInfo culture)
        => new(new Layers(new Layers { Style = new(StyleRole.Overflow) }) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with {
                Role = AccessRole.PopUpButton,
                Label = Reading.Words.Write(culture, "More"),
            },
        }, new Lazy<View>(menu)) { Key = Editing.Key.Slot.Overflow };

    internal static View Overflow(Func<View> menu)
        => new Adaptive(context => Overflow(menu, context.Format.Culture) with { Key = None }) { Key = Editing.Key.Slot.Overflow };
}
