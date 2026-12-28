using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChoiceField<T>(Chosen<T> Value) : View.Component where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Option<Func<T, Key>> Identity { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<Bound<string>> Query { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Key> Hover { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        Bound held = Value switch {
            Chosen<T>.One { Value: var one } => one,
            Chosen<T>.Many { Values: var many } => many,
        };
        bool multiple = Value is Chosen<T>.Many;
        Option<Func<T, Key>> identify = Identity || Item<T>.Identifier;
        Seq<(Key Key, T Item)> offered = toSeq(Offered.IfNone(() => Value switch {
            Chosen<T>.One { Value.Domain: Domain<T>.Offered { Items: var items } } => items,
            Chosen<T>.One or Chosen<T>.Many => StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => toSeq(items.Map(static item => item.Item).OfType<T>()),
                StateShape.Cases { Instances: var instances } => toSeq(instances.OfType<T>()),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
            },
        }).Distinct()
            .Map((item, index) => (Key: identify.Map(id => id(item)).IfNone(() => DefaultKey(item, index)).Under(held.Key), Item: item))
            .DistinctBy(static entry => entry.Key)).Strict();
        HashMap<T, Key> keyed = Keyed.Index(offered.Map(static entry => (entry.Item, entry.Key)));
        HashMap<Key, T> valued = Keyed.Index(offered);
        Seq<Key> keys = offered.Map(static entry => entry.Key).Strict();
        Bound<Selection> selection = Value switch {
            Chosen<T>.One { Value: var one } => Keyed.Chosen(one, KeyOf, (_, key) => valued.Find(key)),
            Chosen<T>.Many { Values: var many } => many.Focused(values => Some<Selection>(new Selection.Many(toSeq(values).Choose(KeyOf).Distinct())),
                (values, chosen) => values.Filter(value => KeyOf(value).IsNone).Union(chosen.Ordered.Choose(valued.Find))),
        };
        Part.Choose choose = new(keys, selection) {
            Toggles = multiple,
            Hovered = held.Settable
                ? Some<Func<Option<Key>, IO<Unit>>>(hovered => hovered.Match(
                    Some: key => selection.Edited(new Edit<Selection>(EditPhase.Preview, chosen => chosen.Pressed(keys, key,
                        multiple ? KeyModifiers.Primary : KeyModifiers.None, clicked: true))),
                    None: () => selection.Edited(new Edit<Selection>(EditPhase.Cancel, static chosen => chosen))))
                : None,
        };
        HashSet<Key> selected = toHashSet(Selection.Of(selection).Ordered);
        View drawn = Value is Chosen<T>.Many { Values: var tokens } && Form == Some(ControlForm.Tokens)
            ? new TokenField<T>(tokens.Focused(static set => Some(toSeq(set)), static (_, listed) => toHashSet(listed))) {
                Offered = offered.Map(static entry => entry.Item),
                Face = Describe,
            }
            : Form.Match(
                Some: form => form.SwitchPartially(
                    (Collapsed: (Func<View>)Collapsible, Menu: (Func<View>)Menu, Linear: (Func<PhysicalAxis, View>)Linear,
                        Face: (Func<(Key Key, T Item), int, View>)OptionFace, Choose: choose, Offered: offered, held.Name),
                    @default: static (state, _) => state.Collapsed(),
                    menu: static state => state.Menu(),
                    radio: static state => state.Linear(PhysicalAxis.Vertical),
                    ring: static state => state.Choose.Drawn(member => new Plotted(PlotPlane.Polar.Unit, state.Offered.Map((entry, index) =>
                        new Pinned(new Vector2((float)index / state.Offered.Count, 1f), member(state.Face(entry, index), entry.Key)))) {
                        BoxSizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
                        Spoken = Accessible.Derived with { Label = state.Name },
                    })),
                None: () => Arrangement.Match(Some: Arranged, None: Collapsible));
        return Readout.Marked(drawn, held) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };

        Option<Key> KeyOf(T value) => identify.Map(id => id(value).Under(held.Key)).Filter(valued.ContainsKey) || keyed.Find(value);
        Item<T> Describe(T item) => Face(item).In(context.Format.Culture);
        View OptionFace((Key Key, T Item) entry, int index) {
            View face = Faced(Describe(entry.Item));
            return face with {
                Spoken = face.Spoken with {
                    Role = multiple ? AccessRole.CheckBox : AccessRole.Radio,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = keys.Count, Selected = selected.Contains(entry.Key) },
                },
            };
        }

        View Linear(PhysicalAxis axis) => offered.IsEmpty ? Empty : choose.Drawn(member => new Flex(axis, offered.Map((entry, index) => {
            View face = OptionFace(entry, index);
            return member(axis == PhysicalAxis.Horizontal ? face with {
                Style = StyleRole.Button,
                BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / offered.Count)) },
            } : new Flex(PhysicalAxis.Horizontal,
                new Layers { Style = new(StyleRole.Checkmark) { States = face.Spoken.Collection.Exists(static set => set.Selected) ? [StyleState.Chosen] : [] } }, face) {
                Align = UnitPoint.Center,
                Spoken = face.Spoken,
            }, entry.Key);
        })) {
            Gap = Gap.Row,
            Style = axis == PhysicalAxis.Horizontal ? new(StyleRole.Segment) : ElementStyle.None,
            Spoken = Accessible.Derived with { Orientation = axis, Label = held.Name },
        });

        View Arranged(Arrangement arrangement)
            => arrangement switch {
                Interfaces.Arrangement.Form => Collapsible(),
                Interfaces.Arrangement.Line => Linear(PhysicalAxis.Horizontal),
                Interfaces.Arrangement.Tabs or Interfaces.Arrangement.Icons or Interfaces.Arrangement.List or Interfaces.Arrangement.Outline
                    or Interfaces.Arrangement.Table or Interfaces.Arrangement.Frames or Interfaces.Arrangement.Gallery or Interfaces.Arrangement.Sheets
                    or Interfaces.Arrangement.Sentence => Listed(arrangement, Find),
            };

        Fitted Collapsible() => new(Linear(PhysicalAxis.Horizontal), Menu()) { Along = PhysicalAxis.Horizontal };
        CollectionView<T> Listed(Arrangement arrangement, Search find)
            => new(Bound.ReadOnly(held.Key, held.Name, offered.Map(static entry => entry.Item)), Face, value => keyed[value]) {
                Arrangement = arrangement, Chosen = selection, ToggleOnPress = multiple, Find = find, Hover = Hover, Pictures = Pictures,
                Hovered = choose.Hovered.Map<Func<Option<T>, IO<Unit>>>(hover => value => hover(value.Bind(keyed.Find))),
            };

        View Menu() {
            Seq<Item<T>> picked = held.Mixed ? [] : offered.Filter(entry => selected.Contains(entry.Key)).Map(entry => Describe(entry.Item)).Strict();
            Option<string> summary = picked.IsEmpty ? None : Some(context.Format.Culture.TextInfo.Listed(picked.Map(static item => item.Name)));
            View face = picked is [var only] ? Faced(only) : summary.Map<View>(static text => new Text(text) { Role = TypeRole.Body, MaxLines = 1 }).IfNone(Bound.Blank);
            View trigger = new Flex(PhysicalAxis.Horizontal, face.Stretched(PhysicalAxis.Horizontal),
                new Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) {
                Key = new Key.Named(nameof(Menu)).Under(held.Key),
                Align = UnitPoint.Leading,
                Style = new(StyleRole.Button) { States = held.Settable ? [] : [StyleState.Disabled] },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = held.Name, Help = held.Help, Value = summary.Map<AccessValue>(static text => new AccessValue.Text(text)) },
            };
            return !held.Settable ? trigger : new Opening(trigger, new Lazy<View>(() => Query.Map<View>(query => new Fitted(Listed(new Arrangement.List(), Find),
                new Flex(PhysicalAxis.Vertical, new TextField(query) { Form = ControlForm.Search, Clears = true },
                    Listed(new Arrangement.List(), query.Value.Map(Search.Of).Filter(static search => !search.Terms.IsEmpty).IfNone(Find))) { Gap = Gap.Row }) { Along = PhysicalAxis.Vertical })
                .IfNone(() => Listed(new Arrangement.List(), Find)))) { Trigger = new Trigger.Press() };
        }
    }

    private static Key DefaultKey(T value, int index)
        => value switch {
            Key key => key,
            string name => new Key.Named(name),
            Enum item => new Key.Named(item.ToString()),
            _ => new Key.Ordinal((uint)index),
        };

    private View Faced(Item<T> item) {
        View face = item.Picture.Map(picture => LivePicture.Pictured(picture, Pictures)).IfNone(() => new Flex(PhysicalAxis.Horizontal,
            item.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(item.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + item.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center,
        });
        return face with { Spoken = face.Spoken.Combine(Accessible.Derived with { Label = item.Name, Help = item.Note }) };
    }
}

public closed record Chosen<T> where T : notnull {
    public sealed record One(Bound<T> Value) : Chosen<T>;
    public sealed record Many(Bound<HashSet<T>> Values) : Chosen<T>;
}
