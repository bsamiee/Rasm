using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Choices<T>(Bound Owner, Seq<(Key Key, T Item)> Rows, Func<T, Item<T>> Face, Option<Func<T, Key>> Identity, CultureInfo Culture) where T : notnull {
    private readonly HashMap<Key, T> _items = Keyed.Index(Rows);
    private readonly HashMap<T, Key> _keys = Keyed.Index(Rows.Map(static row => (row.Item, row.Key)));

    internal static Seq<T> Stated
        => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    internal Option<Key> Hover { get; init; }
    internal Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }

    internal static Choices<T> Of(Bound owner, Seq<T> offered, Func<T, Item<T>> face, CultureInfo culture, Option<Func<T, Key>> identity = default) {
        Option<Func<T, Key>> identify = identity || Item.Identifier<T>();
        return new(owner, toSeq(offered.Distinct().Map((item, index) => (Key: identify.Map(id => id(item)).IfNone(() => item switch {
            Key key => key,
            string name => new Key.Named(name),
            Enum named => new Key.Named(named.ToString()),
            _ => new Key.Ordinal((uint)index),
        }).Under(owner.Key), Item: item)).DistinctBy(static row => row.Key)).Strict(), item => face(item).In(culture), identify, culture);
    }

    // --- [LOOKUP]

    internal Seq<Key> Keys => Rows.Map(static row => row.Key).Strict();

    internal Option<T> Find(Key key) => _items.Find(key);

    internal Option<Key> KeyOf(T item) => Identity.Map(id => id(item).Under(Owner.Key)).Filter(_items.ContainsKey) || _keys.Find(item);

    internal Option<T> Named(string typed)
        => Rows.Map(static row => row.Item).Find(item => Culture.CompareInfo.Compare(Face(item).Name, typed, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) is 0);

    internal Fin<T> Resolved(string typed)
        => (Named(typed) || Some(Search.Of(typed)).Filter(static find => !find.Terms.IsEmpty).Bind(find => Found(find).Head)).ToFin(Fault.Of(SkiaReason.Missing, typed));

    private Seq<T> Found(Search find) => Rows.Map(static row => row.Item).Filter(item => find.Matches(Face(item), Culture));

    // --- [LIST]

    internal CollectionView<T> Arranged(Arrangement arrangement, Search find)
        => new(Bound.ReadOnly(Owner.Key, Owner.Name, Rows.Map(static row => row.Item)), Face, item => KeyOf(item).IfNone(Owner.Key)) {
            Arrangement = arrangement, Find = find, Hover = Hover, Hovered = Hovered,
        };

    internal CollectionView<T> Picking(Search find, Option<T> chosen, Func<T, IO<Unit>> pick)
        => Arranged(new Arrangement.List { ScrollChosenIntoView = true }, find) with {
            Chosen = Some(Bound.ReadOnly<Selection>(Owner.Key, Owner.Name, new Selection.One(chosen.Bind(KeyOf)))),
            Activated = Some(pick),
        };

    internal FieldList Listing(Option<T> chosen, Func<T, IO<Unit>> pick)
        => new(() => Picking(Search.Everything, chosen, pick)) {
            Matching = Some<Func<string, Option<View>>>(typed => Some(Search.Of(typed)).Filter(find => Found(find) switch {
                [] => false,
                [var only] => !string.Equals(Face(only).Name, typed, StringComparison.Ordinal),
                _ => true,
            }).Map<View>(find => Picking(find, Named(typed), pick))),
        };

    // --- [FACES]

    internal static View Drawn(Item<T> item) {
        View face = item.Picture.Map(static picture => LivePicture.Pictured(picture)).IfNone(() => new View.Flex(PhysicalAxis.Horizontal,
            item.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq()
            + Seq<View>(new View.Text(item.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + item.Note.Map<View>(static note => new View.Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center,
        });
        return face with { Spoken = face.Spoken.Combine(Accessible.Derived with { Label = item.Name, Help = item.Note }) };
    }
}

public readonly union Chosen<T>(Bound<T>, Bound<HashSet<T>>, Bound<Seq<T>>) where T : notnull;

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

    public override View Build(BuildContext context) {
        Bound held = Value switch { Bound<T> one => one, Bound<HashSet<T>> set => set, Bound<Seq<T>> list => list };
        CultureInfo culture = held.Formatted(context.Format).Culture;
        bool multiple = Value is not Bound<T>;
        bool typed = Kind == Some(ControlKind.Text) || Kind == Some(ControlKind.Tokens) || (Value is Bound<Seq<T>> && Kind.IsNone && Arrangement.IsNone);
        Choices<T> stated = Choices<T>.Of(held, Offered.IfNone(() => Value is Bound<T> { Domain: Domain<T>.Offered { Items: var items } } ? items : Choices<T>.Stated),
            Face, culture, Identity);
        Seq<Key> keys = stated.Keys;
        Bound<Selection> selection = Value switch {
            Bound<T> one => Keyed.Chosen(one, stated.KeyOf, (_, key) => stated.Find(key)),
            Bound<HashSet<T>> set => set.Focused(values => Some<Selection>(new Selection.Many(toSeq(values).Choose(stated.KeyOf).Distinct())),
                (values, chosen) => values.Filter(value => stated.KeyOf(value).IsNone).Union(chosen.Ordered.Choose(stated.Find))),
            Bound<Seq<T>> list => list.Focused(values => Some<Selection>(new Selection.Many(values.Choose(stated.KeyOf).Distinct())), (values, chosen) => {
                HashSet<Key> before = toHashSet(values.Choose(stated.KeyOf));
                return values.Filter(value => stated.KeyOf(value).ForAll(chosen.Holds)) + chosen.Ordered.Filter(key => !before.Contains(key)).Choose(stated.Find);
            }),
        };
        Interaction.Choose choose = new(keys, selection) {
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
        };
        HashSet<Key> selected = toHashSet(Selection.Of(selection).Ordered);
        return typed ? Typed()
            : Kind.Match(
                Some: kind => kind.SwitchPartially(
                    (Collapsed: (Func<View>)Collapsed, Menu: (Func<View>)Menu, Radial: (Func<View>)Radial, Linear: (Func<PhysicalAxis, View>)Linear),
                    @default: static (state, _) => state.Collapsed(),
                    menu: static state => state.Menu(),
                    radio: static state => state.Linear(PhysicalAxis.Vertical),
                    radial: static state => state.Radial()),
                None: () => Arrangement.Match(Some: Arranged, None: Collapsed)).Showing(held) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };

        View Offer((Key Key, T Item) row, int index) {
            View face = Choices<T>.Drawn(choices.Face(row.Item));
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
            choices.Rows.Map((row, index) => new Positioned(new Vector2((float)index / keys.Count, 1f), member(Offer(row, index), row.Key)))) {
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
            Option<string> summary = picked.IsEmpty ? None : Some(context.Format.Listed(picked.Map(static item => item.Name)));
            View face = picked is [var only] ? Choices<T>.Drawn(only)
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
            => Value is Bound<T> one ? choices.Picking(find, one.Value, value => one.Write(EditPhase.Commit, value) >> after) : Changing(new Arrangement.List(), find);

        View Typed()
            => Value switch {
                Bound<T> one => TextField.Projected(one, value => choices.Face(value).Name, (_, typed) => choices.Resolved(typed), previews: false) with {
                    Icon = one.Value.Bind(value => choices.Face(value).Icon),
                    Placeholder = Placeholder,
                    Opens = choices.Listing(one.Value, value => one.Write(EditPhase.Commit, value)),
                },
                Bound<HashSet<T>> set => Tokens(set.Focused(static held => Some(toSeq(held)), static (_, listed) => toHashSet(listed)), culture),
                Bound<Seq<T>> list => Tokens(list, culture),
            };
    }

    // --- [TOKENS]

    private View Tokens(Bound<Seq<T>> value, CultureInfo culture) {
        Func<T, Key> identify = (Identity || Item.Identifier<T>()).IfNone(static () => static item => Item.KeyOf(item));
        Seq<(Key Key, T Item)> Counted(Seq<T> held) => held.Fold((Counts: HashMap<Key, uint>(), Tokens: Seq<(Key, T)>()), (state, item) => {
            Key identity = identify(item);
            uint count = state.Counts.Find(identity).IfNone(0u);
            return (state.Counts.AddOrUpdate(identity, count + 1u), state.Tokens.Add((new Key.Ordinal(count).Under(identity), item)));
        }).Tokens;
        Seq<T> items = value.Value.IfNone([]);
        Seq<(Key Key, T Item)> tokens = Counted(items).Strict();
        Seq<Key> keys = tokens.Map(static token => token.Key).Strict();
        HashSet<Key> window = toHashSet(keys);
        HashSet<Key> taken = toHashSet(items.Map(identify));
        Choices<T> choices = Choices<T>.Of(value,
            (Offered.IfNone(static () => Choices<T>.Stated) + (value.Domain is Domain<Seq<T>>.Text { Rules.Suggestions: var suggestions }
                ? suggestions.Choose(static text => text is T held ? Some(held) : None) : [])).Filter(item => !taken.Contains(identify(item))),
            Face, culture, Identity);
        IO<Unit> Added(T item) => value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current => current.Add(item)));
        IO<Unit> Removed(Key token) => value.Edited(new Edit<Seq<T>>(EditPhase.Commit,
            current => Counted(current).Filter(held => held.Key != token).Map(static held => held.Item)));
        Interaction.Choose choose = new(keys) {
            Order = value.Settable ? Some(value.Focused(current => Some(Counted(current).Map(static token => token.Key)),
                (current, order) => Keyed.Reordered(Counted(current), static token => token.Key, window, order).Map(static token => token.Item))) : None,
            Ordered = value.Settable,
            Removable = value.Settable,
        };
        View chips = choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, tokens.Map(token => {
            Item<T> face = choices.Face(token.Item);
            return member(new Flex(PhysicalAxis.Horizontal, Choices<T>.Drawn(face with { Note = None }).Cons(value.Settable
                ? Seq<View>(Buttons.Dismiss(new Key.Named("Remove").Under(token.Key), Readout.Words.Write(culture, "Item.Remove", ("item", face.Name)), Removed(token.Key)))
                : [])) {
                Align = UnitPoint.Center,
                Style = StyleRole.Chip,
                Spoken = Accessible.Derived with { Role = AccessRole.ListItem, Label = face.Name, Help = face.Note },
            }, token.Key);
        })) { Wraps = true, Gap = Gap.Row });
        View entry = (TextField.Projected(value with { Key = new Key.Named(nameof(TextField)).Under(value.Key) }, static _ => "",
            (held, typed) => Read(typed).Map(item => held.IfNone([]).Add(item)), previews: false) with {
            Placeholder = items.IsEmpty ? Placeholder : None,
        }).WithState(StyleState.Borderless);
        return new FieldFrame(value, [chips, .. value.Settable ? Seq(entry) : []]) {
            Wraps = true,
            Opens = choices.Rows.IsEmpty ? None : choices.Listing(None, Added),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }.Drawn(culture);

        Fin<T> Read(string typed) => typed is T text ? choices.Named(typed).IfNone(text) : choices.Resolved(typed);
    }
}

public sealed record PickerField<T>(Bound<Option<T>> Value, Func<SKRect, IO<Option<T>>> Pick) : View.Component where T : notnull {
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<string> Placeholder { get; init; }
    public bool Clears { get; init; } = true;
    public Seq<View> Actions { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Submitted { get; init; }

    public PickerField(Bound<T> value, Func<SKRect, IO<Option<T>>> pick)
        : this(value.Mapped(static current => Some(current), chosen => chosen.ToFin(Fault.Of(EditingReason.Missing, value.Key))), pick) => Clears = false;

    public override View Build(BuildContext context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Option<T> held = Value.Mixed ? None : Value.Value.Flatten();
        Option<Item<T>> face = held.Map(item => Face(item).In(culture));
        Option<AccessValue> spoken = (face.Map(static item => item.Name) || Placeholder).Map<AccessValue>(static text => new AccessValue.Text(text));
        Option<IO<Unit>> clear = Clears && Value.Settable && held.IsSome ? Some(Apply(None)) : None;
        View trigger = new Flex(PhysicalAxis.Horizontal,
            face.Map(Choices<T>.Drawn).IfNone(() => Value.Mixed ? Bound.Blank : new Text { Role = TypeRole.Body, MaxLines = 1, Placeholder = Placeholder }).Stretched(PhysicalAxis.Horizontal),
            new Layers { Style = StyleRole.Overflow }) {
            Key = new Key.Named(nameof(Pick)).Under(Value.Key),
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Interaction = Value.Settable
                    ? Some<Interaction>(new Interaction.Press(frame => Pick(frame).Bind(picked => picked.IsSome ? Apply(picked) : unitIO)) {
                        Reset = Value.Restored || Value.Default.Map(_ => Value.Reset),
                        Delete = clear,
                    })
                    : None,
            },
            Spoken = (Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Readout.Words.Write(culture, "Value.Browse", ("field", Value.Name)),
                Value = spoken,
            }).Describing(Value),
        };
        return new FieldFrame(Value, trigger) {
            Cleared = clear,
            Actions = Actions,
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Value = spoken },
        }.Drawn(culture);

        IO<Unit> Apply(Option<T> next) => Value.Write(EditPhase.Commit, next) >> Submitted.Map(submit => submit(next)).IfNone(unitIO);
    }
}
