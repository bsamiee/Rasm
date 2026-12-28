using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChoiceField<T>(Chosen<T> Value) : View.Component where T : notnull {
    public Option<ControlKind> Kind { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Option<Func<T, Key>> Identity { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<string> Placeholder { get; init; }
    public Option<Bound<string>> Query { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Key> Hover { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        Bound held = Value.Bound;
        bool multiple = Value is Chosen<T>.Many;
        Choices<T> stated = Choices<T>.Of(held, Offered.IfNone(() => Value is Chosen<T>.One { Value.Domain: Domain<T>.Offered { Items: var items } }
            ? items : Choices<T>.Stated), Face, context.Format.Culture, Identity);
        Seq<Key> keys = stated.Keys;
        Bound<Selection> selection = Value switch {
            Chosen<T>.One { Value: var one } => Keyed.Chosen(one, stated.KeyOf, (_, key) => stated.Find(key)),
            Chosen<T>.Many { Values: var many } => many.Focused(values => Some<Selection>(new Selection.Many(toSeq(values).Choose(stated.KeyOf).Distinct())),
                (values, chosen) => values.Filter(value => stated.KeyOf(value).IsNone).Union(chosen.Ordered.Choose(stated.Find))),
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
        Choices<T> choices = stated with {
            Hover = Hover,
            Hovered = choose.Hovered.Map<Func<Option<T>, IO<Unit>>>(hover => value => hover(value.Bind(stated.KeyOf))),
            Pictures = Pictures,
        };
        HashSet<Key> selected = toHashSet(Selection.Of(selection).Ordered);
        return Kind == Some(ControlKind.Text) || Kind == Some(ControlKind.Tokens) ? Typed()
            : Kind.Match(
                Some: kind => kind.SwitchPartially(
                    (Collapsed: (Func<View>)Collapsed, Menu: (Func<View>)Menu, Radial: (Func<View>)Radial, Linear: (Func<PhysicalAxis, View>)Linear),
                    @default: static (state, _) => state.Collapsed(),
                    menu: static state => state.Menu(),
                    radio: static state => state.Linear(PhysicalAxis.Vertical),
                    radial: static state => state.Radial()),
                None: () => Arrangement.Match(Some: Arranged, None: Collapsed)).Showing(held) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };

        View Offer((Key Key, T Item) row, int index) {
            View face = Choices<T>.Drawn(choices.Face(row.Item), Pictures);
            return face with {
                Spoken = face.Spoken with {
                    Role = multiple ? AccessRole.CheckBox : AccessRole.Radio,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = keys.Count, Selected = selected.Contains(row.Key) },
                },
            };
        }

        View Linear(PhysicalAxis axis) => choices.Rows.IsEmpty ? Empty : choose.Drawn(member => new Flex(axis, choices.Rows.Map((row, index) => {
            View face = Offer(row, index);
            return member(axis == PhysicalAxis.Horizontal ? face with {
                Style = StyleRole.Button,
                BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / keys.Count)) },
            } : new Flex(PhysicalAxis.Horizontal,
                new Layers { Style = new(StyleRole.Checkmark) { States = selected.Contains(row.Key) ? [StyleState.Chosen] : [] } }, face) {
                Align = UnitPoint.Center,
                Spoken = face.Spoken,
            }, row.Key);
        })) {
            Gap = Gap.Row,
            Style = axis == PhysicalAxis.Horizontal ? new(StyleRole.Segment) : ElementStyle.None,
            Spoken = Accessible.Derived with { Orientation = axis, Label = held.Name },
        });

        View Radial() => choose.Drawn(member => new Plotted(PlotPlane.Polar.Unit,
            choices.Rows.Map((row, index) => new Pinned(new Vector2((float)index / keys.Count, 1f), member(Offer(row, index), row.Key)))) {
            BoxSizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
            Spoken = Accessible.Derived with { Label = held.Name },
        });

        View Arranged(Arrangement arrangement)
            => arrangement switch {
                Forms.Arrangement.Form => Collapsed(),
                Forms.Arrangement.Line => Linear(PhysicalAxis.Horizontal),
                Forms.Arrangement.Tabs or Forms.Arrangement.Icons or Forms.Arrangement.List or Forms.Arrangement.Outline
                    or Forms.Arrangement.Table or Forms.Arrangement.Frames or Forms.Arrangement.Gallery or Forms.Arrangement.Sheets
                    or Forms.Arrangement.Sentence => Changing(arrangement, Find),
            };

        CollectionView<T> Changing(Arrangement arrangement, Search find) => choices.Arranged(arrangement, find) with { Chosen = selection, ToggleOnPress = multiple };

        View Collapsed() => new Fitted(Linear(PhysicalAxis.Horizontal), Menu()) { Along = PhysicalAxis.Horizontal };

        View Menu() {
            Seq<Item<T>> picked = held.Mixed ? [] : choices.Rows.Filter(row => selected.Contains(row.Key)).Map(row => choices.Face(row.Item)).Strict();
            Option<string> summary = picked.IsEmpty ? None : Some(context.Format.Culture.TextInfo.Listed(picked.Map(static item => item.Name)));
            View face = picked is [var only] ? Choices<T>.Drawn(only, Pictures)
                : summary.Map<View>(static text => new Text(text) { Role = TypeRole.Body, MaxLines = 1 })
                    .IfNone(() => held.Mixed ? Bound.Blank : new Text { Role = TypeRole.Body, MaxLines = 1, Placeholder = Placeholder });
            View trigger = new Flex(PhysicalAxis.Horizontal, face.Stretched(PhysicalAxis.Horizontal),
                new Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) {
                Key = new Key.Named(nameof(Menu)).Under(held.Key),
                Align = UnitPoint.Leading,
                Style = new(StyleRole.Button) { States = held.Settable ? [] : [StyleState.Disabled] },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = held.Name, Help = held.Help, Value = summary.Map<AccessValue>(static text => new AccessValue.Text(text)) },
            };
            return !held.Settable ? trigger : new Opening(trigger, () => Query.Map<View>(query => new Fitted(Popup(Find, unitIO),
                new Flex(PhysicalAxis.Vertical, new TextField(query) { Kind = ControlKind.Search },
                    Popup(query.Value.Map(Search.Of).Filter(static search => !search.Terms.IsEmpty).IfNone(Find), query.Write(EditPhase.Commit, ""))) { Gap = Gap.Row }) { Along = PhysicalAxis.Vertical })
                .IfNone(() => Popup(Find, unitIO)));
        }

        View Popup(Search find, IO<Unit> after)
            => Value switch {
                Chosen<T>.One { Value: var one } => choices.Picking(find, one.Value, value => one.Write(EditPhase.Commit, value) >> after),
                Chosen<T>.Many => Changing(new Arrangement.List(), find),
            };

        View Typed()
            => Value switch {
                Chosen<T>.One { Value: var one } => TextField.Projected(one, value => choices.Face(value).Name, (_, typed) => choices.Resolved(typed), previews: false) with {
                    Icon = one.Value.Bind(value => choices.Face(value).Icon),
                    Placeholder = Placeholder,
                    Opens = choices.Listing(one.Value, value => one.Write(EditPhase.Commit, value)),
                },
                Chosen<T>.Many { Values: var many } => new TokenField<T>(many.Focused(static set => Some(toSeq(set)), static (_, listed) => toHashSet(listed))) {
                    Offered = choices.Rows.Map(static row => row.Item),
                    Face = Face,
                    Placeholder = Placeholder,
                    Pictures = Pictures,
                },
            };
    }
}

public closed record Chosen<T> where T : notnull {
    public sealed record One(Bound<T> Value) : Chosen<T>;

    public sealed record Many(Bound<HashSet<T>> Values) : Chosen<T>;

    internal Bound Bound
        => this switch {
            One { Value: var one } => one,
            Many { Values: var many } => many,
        };
}
