using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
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
using SuperLinq;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Choices<T>(Bound Owner, Seq<(Key Key, T Item)> Rows, Func<T, Item<T>> Describe, Option<Func<T, Key>> Identity, QuantityFormat Format) where T : notnull {
    private readonly HashMap<Key, T> _items = Keyed.Index(Rows);
    private readonly HashMap<T, Key> _keys = Keyed.Index(Rows.Map(static row => (row.Item, row.Key)));

    internal Option<Key> Hover { get; init; }
    internal Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }

    internal static Seq<T> Stated
        => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    internal static Seq<T> Offered(Bound<T> value) => value.Domain is Domain<T>.Offered { Items: var items } ? items : Stated;

    internal static Choices<T> Of(Bound owner, Seq<T> offered, Func<T, Item<T>> face, QuantityFormat format, Option<Func<T, Key>> identity = default) {
        Option<Func<T, Key>> identify = identity || Item.Identifier<T>();
        return new(owner, toSeq(offered.Distinct().Map((item, index) => (Key: identify.Map(id => id(item)).IfNone(() => item switch {
            Key key => key,
            string name => new Key.Named(name),
            Enum named => new Key.Named(named.ToString()),
            _ => new Key.Ordinal((uint)index),
        }).Under(owner.Key), Item: item)).DistinctBy(static row => row.Key)).Strict(), face, identify, format);
    }

    // --- [LOOKUP]

    internal Option<T> Find(Key key) => _items.Find(key);
    internal Item<T> Face(T item) => Describe(item).In(Format.Culture);
    internal Option<Key> KeyOf(T item) => Identity.Map(id => id(item).Under(Owner.Key)).Filter(_items.ContainsKey) || _keys.Find(item);

    internal Option<T> Named(string typed)
        => Rows.Map(static row => row.Item).Find(item => Format.Culture.CompareInfo.Compare(Face(item).Name, typed, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) is 0);

    internal Fin<T> Resolved(string typed)
        => (Named(typed) || Some(Search.Of(typed)).Filter(static find => !find.Terms.IsEmpty).Bind(find => Found(find).Head)).ToFin(Fault.Of(SkiaReason.Missing, typed));

    private Seq<T> Found(Search find) => Rows.Map(static row => row.Item).Filter(item => find.Matches(Face(item), Format.Culture));

    // --- [LIST]

    internal CollectionView<T> Arranged(Arrangement arrangement, Search find)
        => new(Bound.ReadOnly(Owner.Key, Owner.Name, Rows.Map(static row => row.Item)) with { Format = Format }, Describe, item => _keys[item]) {
            Arrangement = arrangement, Find = find, Hover = Hover, Hovered = Hovered,
        };

    internal CollectionView<T> Picking(Search find, Option<T> chosen, Func<T, IO<Unit>> pick)
        => Arranged(new Arrangement.List { ScrollChosenIntoView = true }, find) with {
            Chosen = Some(Bound.ReadOnly<Selection>(Owner.Key, Owner.Name, new Selection.One(chosen.Bind(KeyOf)))),
            Activated = Some(pick),
        };

    internal Func<View, View.Opening> Listing(Option<T> chosen, Func<T, IO<Unit>> pick)
        => owner => new(owner, () => Picking(Search.Everything, chosen, pick)) {
            Matching = Some<Func<string, Option<View>>>(typed => Some(Search.Of(typed)).Filter(find => Found(find).Take(2) switch {
                [] => false,
                [var only] => !string.Equals(Face(only).Name, typed, StringComparison.Ordinal),
                _ => true,
            }).Map<View>(find => Picking(find, Named(typed), pick))),
        };

    // --- [FACES]

    internal static View Drawn(Item<T> item) {
        View face = item.Picture.Map(static picture => LivePicture.Pictured(picture)).IfNone(() => item.Lined(TypeRole.Body));
        return face with { Accessibility = face.Accessibility.Combine(new() { Label = item.Name, Help = item.Note }) };
    }
}

public readonly union Chosen<T>(Bound<T>, Bound<HashSet<T>>, Bound<Seq<T>>) where T : notnull;

public sealed record ChoiceField<T>(Chosen<T> Value) : View.Component, IResults where T : notnull {
    public Option<ControlKind> Kind { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Option<Func<T, Key>> Identity { get; init; }
    public Func<T, Item<T>> Face { get; init; } = Item.Of;
    public Option<string> Placeholder { get; init; }
    public Option<Bound<string>> Query { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Key> Hover { get; init; }

    Option<IO<Unit>> IResults.First(BuildContext context)
        => Kind.IsNone && Arrangement.IsSome && Build(context) is IResults results ? results.First(context) : None;

    public override View Build(BuildContext context) {
        bool typed = Kind == Some(ControlKind.Text) || Kind == Some(ControlKind.Tokens);
        return Value switch {
            Bound<T> one => Presented(context, one, typed),
            Bound<HashSet<T>> set => typed ? Tokens(set.Mapped(static held => toSeq(held), static listed => toHashSet(listed)), context) : Presented(context, set),
            Bound<Seq<T>> list => typed || (Kind.IsNone && Arrangement.IsNone) ? Tokens(list, context) : Presented(context, list),
        };
    }

    private View Presented(BuildContext context, Bound held, bool typed = false) {
        if (held is Bound<string> text && (Accessibility.Secret || TextField.Masked(text.Domain, Kind)))
            return new TextField(text) { Kind = ControlKind.Secret, Placeholder = Placeholder };

        QuantityFormat format = held.Formatted(context.Format);
        bool multiple = Value is not Bound<T>;
        Choices<T> stated = Choices<T>.Of(held, Offered.IfNone(() => Value is Bound<T> single ? Choices<T>.Offered(single) : Choices<T>.Stated),
            Face, format, Identity);
        Seq<Key> keys = stated.Rows.Map(static row => row.Key).Strict();
        Bound<Selection> bound = Value switch {
            Bound<T> one => Keyed.Chosen(one, stated.KeyOf, (_, key) => stated.Find(key)),
            Bound<HashSet<T>> set => set.Focused(values => Some<Selection>(new Selection.Many(toSeq(values).Choose(stated.KeyOf).Distinct())),
                (values, chosen) => values.Filter(value => stated.KeyOf(value).IsNone).Union(chosen.Ordered.Choose(stated.Find))),
            Bound<Seq<T>> list => list.Focused(values => Some<Selection>(new Selection.Many(values.Choose(stated.KeyOf).Distinct())), (values, chosen) => {
                Seq<(T Value, Option<Key> Key)> keyed = values.Map(value => (value, stated.KeyOf(value))).Strict();
                HashSet<Key> before = toHashSet(keyed.Choose(static item => item.Key));
                HashSet<Key> kept = toHashSet(chosen.Ordered);
                return keyed.Filter(item => item.Key.ForAll(kept.Contains)).Map(static item => item.Value) + chosen.Ordered.Filter(key => !before.Contains(key)).Choose(stated.Find);
            }),
        };
        Bound<Selection> selection = multiple && bound.Mixed ? Shared() : bound;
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
        return typed && Value is Bound<T> field ? TextField.Projected(field, value => choices.Face(value).Name, (_, input) => choices.Resolved(input), previews: false) with {
            Icon = field.Value.Bind(value => choices.Face(value).Icon),
            Placeholder = Placeholder,
            Opens = choices.Listing(field.Value, value => field.Write(EditPhase.Commit, value)),
        }
            : Kind.Match(
                Some: kind => kind.SwitchPartially(
                    (Collapsed: (Func<View>)Collapsed, Menu: (Func<View>)Menu, Radial: (Func<View>)Radial, Linear: (Func<PhysicalAxis, View>)Linear),
                    @default: static (state, _) => state.Collapsed(),
                    menu: static state => state.Menu(),
                    radio: static state => state.Linear(PhysicalAxis.Vertical),
                    radial: static state => state.Radial()),
                None: () => Arrangement.Match(Some: Arranged, None: Collapsed)).Showing(held) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };

        Bound<Selection> Shared() {
            Seq<Selection> samples = bound.Samples;
            Seq<Key> chosen = samples.Head.Map(static sample => sample.Ordered).IfNone([]);
            HashSet<Key> common = samples.Tail.FoldWhile(toHashSet(chosen), static (held, sample) => held.Intersect(sample.Ordered), static step => !step.State.IsEmpty);
            Selection.Many selected = new(chosen.Filter(common.Contains).Strict());
            return bound with {
                Value = selected,
                Edited = edit => bound.Edited(edit.Lifted<Selection>((current, change) => change(selected).Map(next => current
                    .Changed(SelectionChange.Exclude, toSeq(common.Except(next.Ordered)))
                    .Changed(SelectionChange.Include, next.Ordered.Filter(key => !common.Contains(key)))))),
            };
        }

        View Linear(PhysicalAxis axis) => choices.Rows.IsEmpty ? Empty
            : choose.Segmented(axis, held.Name, choices.Rows.Map(row => (row.Key, Choices<T>.Drawn(choices.Face(row.Item)))));

        View Radial() => choose.Drawn(member => new Plotted(PlotPlane.Polar.Unit, choices.Rows.Map((row, index) => new Positioned(new Vector2((float)index / keys.Count, 1f),
            member(choose.Offered(Choices<T>.Drawn(choices.Face(row.Item)), row.Key, index), row.Key)))) {
            BoxSizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
            Accessibility = new() { Label = held.Name },
        });

        View Arranged(Arrangement arrangement)
            => arrangement switch {
                Forms.Arrangement.Form => Collapsed(),
                Forms.Arrangement.Line => Linear(PhysicalAxis.Horizontal),
                Forms.Arrangement.Tabs or Forms.Arrangement.Icons or Forms.Arrangement.List
                    or Forms.Arrangement.Table or Forms.Arrangement.Frames or Forms.Arrangement.Gallery or Forms.Arrangement.Sheets
                    or Forms.Arrangement.Sentence => Changing(arrangement, Find),
            };

        CollectionView<T> Changing(Arrangement arrangement, Search find) => choices.Arranged(arrangement, find) with { Chosen = selection, ToggleOnPress = multiple };
        View Collapsed() => new Fitted(Linear(PhysicalAxis.Horizontal), Menu()) { Along = PhysicalAxis.Horizontal };

        View Menu() {
            HashSet<Key> selected = toHashSet(Selection.Of(selection).Ordered);
            Seq<Item<T>> picked = held.Mixed ? [] : choices.Rows.Filter(row => selected.Contains(row.Key)).Map(row => choices.Face(row.Item)).Strict();
            Option<string> summary = picked.IsEmpty ? None : Some(format.Listed(picked.Map(static item => item.Name)));
            View face = picked is [var only] ? Choices<T>.Drawn(only)
                : summary.Map<View>(static text => new Text(text) { Role = TypeRole.Body, MaxLines = 1 }).IfNone(() => held.Unset(Placeholder));
            return new FieldFrame(held, face.Stretched(PhysicalAxis.Horizontal)) {
                Key = new Key.Named(nameof(Menu)).Under(held.Key),
                Role = StyleRole.Button,
                States = held.Settable ? [] : [StyleState.Disabled],
                Opens = Some<Func<View, Opening>>(owner => new(owner, () => Query.IsNone ? Popup(None) : new Fitted(Popup(None), Popup(Query)) { Along = PhysicalAxis.Vertical })),
                Accessibility = new() { Role = AccessibilityRole.PopUpButton, Value = summary },
            }.Drawn(format.Culture);
        }

        CollectionView<T> Popup(Option<Bound<string>> query) {
            Search find = Search.Everything.With(query).Terms.IsEmpty ? Find : Search.Everything;
            return (Value is Bound<T> one
                ? choices.Picking(find, one.Value, value => one.Write(EditPhase.Commit, value) >> query.Map(static asked => asked.Write(EditPhase.Commit, "")).IfNone(unitIO))
                : Changing(new Arrangement.List(), find)) with { Query = query };
        }
    }

    private View Tokens(Bound<Seq<T>> value, BuildContext context) {
        QuantityFormat format = value.Formatted(context.Format);
        Func<T, Key> identify = (Identity || Item.Identifier<T>()).IfNone(static () => static item => Item.KeyOf(item));
        Seq<(Key Key, T Item, Key Identity)> Counted(Seq<T> held)
            => toSeq(held.Map(item => (Identity: identify(item), Item: item)).IndexBy(static row => row.Identity))
                .Map(static row => (new Key.Ordinal((uint)row.index).Under(row.item.Identity), row.item.Item, row.item.Identity));
        Seq<(Key Key, T Item, Key Identity)> tokens = Counted(value.Value.IfNone([])).Strict();
        HashSet<Key> present = toHashSet(tokens.Map(static token => token.Identity));
        Seq<Key> keys = tokens.Map(static token => token.Key).Strict();
        HashSet<Key> window = toHashSet(keys);
        Choices<T> choices = Choices<T>.Of(value,
            (Offered.IfNone(static () => Choices<T>.Stated) + (value.Domain is Domain<Seq<T>>.Text { Rules.Suggestions: var suggestions }
                ? suggestions.Choose(static text => text is T held ? Some(held) : None) : [])).Filter(item => !present.Contains(identify(item))),
            Face, format, Identity);
        IO<Unit> Added(T item) => value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current => current.Add(item)));
        IO<Unit> Removed(Key token) => value.Edited(new Edit<Seq<T>>(EditPhase.Commit,
            current => Counted(current).Filter(held => held.Key != token).Map(static held => held.Item)));
        Interaction.Choose choose = new(keys) {
            Order = value.Settable ? Some(value.Focused(current => Some(Counted(current).Map(static token => token.Key)),
                (current, order) => Keyed.Reordered(Counted(current), static token => token.Key, window, order).Map(static token => token.Item))) : None,
            Ordered = value.Settable && Value is Bound<Seq<T>>,
            Removable = value.Settable,
        };
        View chips = choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, tokens.Map(token => {
            Item<T> face = choices.Face(token.Item);
            return member(new Flex(PhysicalAxis.Horizontal, Choices<T>.Drawn(face with { Note = None }).Cons(value.Settable
                ? Seq<View>(Buttons.Dismiss(new Key.Named("Remove").Under(token.Key), Readout.Words.Write(format.Culture, "Item.Remove", ("item", face.Name)), Removed(token.Key)))
                : [])) {
                Align = UnitPoint.Center,
                Style = StyleRole.Chip,
                Accessibility = new() { Role = AccessibilityRole.ListItem, Label = face.Name, Help = face.Note },
            }, token.Key);
        })) { Wraps = true, Gap = Gap.Row });
        View entry = (TextField.Projected(value with { Key = new Key.Named(nameof(TextField)).Under(value.Key) }, static _ => "",
            (held, typed) => Read(typed).Map(item => held.IfNone([]).Add(item)), previews: false) with {
            Placeholder = tokens.IsEmpty ? Placeholder : None,
        }).WithState(StyleState.Borderless);
        return new FieldFrame(value, [chips, .. value.Settable ? Seq(entry) : []]) {
            Wraps = true,
            Opens = choices.Rows.IsEmpty ? None : choices.Listing(None, Added),
            Accessibility = new() { Role = AccessibilityRole.Group },
        }.Drawn(format.Culture);

        Fin<T> Read(string typed) => typed is T text ? choices.Named(typed).IfNone(text) : choices.Resolved(typed);
    }
}

public sealed record PickerField<T>(Bound<Option<T>> Value, Func<SKRect, IO<Option<T>>> Pick) : View.Component where T : notnull {
    public Func<T, Item<T>> Face { get; init; } = Item.Of;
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
        Option<string> spoken = face.Map(static item => item.Name) || Placeholder;
        Option<IO<Unit>> clear = Clears && Value.Settable && held.IsSome ? Some(Apply(None)) : None;
        View trigger = new Flex(PhysicalAxis.Horizontal,
            face.Map(Choices<T>.Drawn).IfNone(() => Value.Unset(Placeholder)).Stretched(PhysicalAxis.Horizontal),
            new Layers { Style = StyleRole.Overflow }) {
            Key = new Key.Named(nameof(Pick)).Under(Value.Key),
            Align = UnitPoint.Center,
            Width = Sizing.Fill,
            Behavior = Behavior.None with {
                Interaction = Value.Settable
                    ? Some<Interaction>(new Interaction.Press(frame => Pick(frame).Bind(picked => picked.IsSome ? Apply(picked) : unitIO)) {
                        Reset = Value.Restored || Value.Default.Map(_ => Value.Reset),
                        Delete = clear,
                    })
                    : None,
            },
            Accessibility = new AccessibilityProperties {
                Role = AccessibilityRole.Button,
                Label = Readout.Words.Write(culture, "Value.Browse", ("field", Value.Name)),
                Value = spoken,
            }.Describing(Value),
        };
        return new FieldFrame(Value, trigger) {
            Cleared = clear,
            Actions = Actions,
            Accessibility = new() { Role = AccessibilityRole.Group, Value = spoken },
        }.Drawn(culture);

        IO<Unit> Apply(Option<T> next) => Value.Write(EditPhase.Commit, next) >> Submitted.Map(submit => submit(next)).IfNone(unitIO);
    }
}
