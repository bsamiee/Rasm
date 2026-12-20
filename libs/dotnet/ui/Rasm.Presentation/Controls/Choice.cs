using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Choice<T>(Chosen<T> Value) : View.Component where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<Bound<string>> Query { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Key> Hover { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    // --- [DRAWING]

    private Bound Held
        => Value switch {
            Chosen<T>.One { Value: var one } => one,
            Chosen<T>.Many { Values: var many } => many,
        };

    public override View Drawn(Context context) => (this with { Face = value => Face(value).In(context.Format.Culture) }).Laid(context);

    private View Laid(Context context) {
        Bound held = Held;
        Seq<(Key Key, T Item)> offered = Offered.IfNone(() => Choices).Map((item, index) => (Key: new Key.Ordinal((uint)index).Under(held.Key), Item: item)).Strict();
        HashMap<T, Key> keyed = toHashMap(offered.Map(static entry => (entry.Item, entry.Key)));
        Seq<Key> keys = offered.Map(static entry => entry.Key).Strict();
        Bound<Selection> selection = Selected(keyed, toHashMap(offered));
        Part.Choose choose = new(keys, selection) {
            Hovered = held.Settable
                ? Some<Func<Option<Key>, IO<Unit>>>(hovered => hovered.Match(
                    Some: key => selection.Edited(new Edit<Selection>(EditPhase.Preview, chosen => chosen.Pressed(keys, key, Value switch {
                        Chosen<T>.One => KeyModifiers.None,
                        Chosen<T>.Many => KeyModifiers.Primary,
                    }, clicked: true))),
                    None: () => selection.Edited(new Edit<Selection>(EditPhase.Cancel, static chosen => chosen))))
                : None,
        };
        (Choice<T> Choice, Part.Choose Choose, Seq<(Key Key, T Item)> Offered, HashMap<T, Key> Keyed, Context Context) shown = (this, choose, offered, keyed, context);
        View drawn = Value switch {
            Chosen<T>.Many { Values: var many } when Form.Exists(static form => form == ControlForm.Tokens)
                => new Tokens<T>(many.Focused(static set => Some(toSeq(set)), static (_, listed) => toHashSet(listed))) {
                    Offered = Some(offered.Map(static entry => entry.Item)),
                    Face = Face,
                },
            Chosen<T>.One or Chosen<T>.Many => Form.Match(
                Some: form => form.SwitchPartially(
                    shown,
                    @default: static (held, _) => Collapsible(held),
                    menu: static held => held.Choice.Menu(held.Choose, held.Offered, held.Keyed, held.Context),
                    radio: static held => held.Choice.Radio(held.Choose, held.Offered),
                    ring: static held => held.Choice.Ring(held.Choose, held.Offered)),
                None: () => Arrangement.Match(
                    Some: arrangement => arrangement switch {
                        Interfaces.Arrangement.Form => Collapsible(shown),
                        Interfaces.Arrangement.Line => Segments(choose, offered),
                        Interfaces.Arrangement.Tabs or Interfaces.Arrangement.Icons or Interfaces.Arrangement.List or Interfaces.Arrangement.Outline
                            or Interfaces.Arrangement.Table or Interfaces.Arrangement.Frames or Interfaces.Arrangement.Gallery or Interfaces.Arrangement.Sheets
                                or Interfaces.Arrangement.Sentence => Listed(arrangement, choose, offered, keyed, Search.Everything),
                    },
                    None: () => Collapsible(shown))),
        };
        return Reading.Marked(drawn, held) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private static Fitted Collapsible((Choice<T> Choice, Part.Choose Choose, Seq<(Key Key, T Item)> Offered, HashMap<T, Key> Keyed, Context Context) shown)
        => new(shown.Choice.Segments(shown.Choose, shown.Offered), shown.Choice.Menu(shown.Choose, shown.Offered, shown.Keyed, shown.Context)) { Along = PhysicalAxis.Horizontal };

    private View Segments(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, offered.Map(entry => member(Faced(entry.Item) with {
            Style = new(StyleRole.Button),
            BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / offered.Count)) },
        }, entry.Key))) {
            Style = new(StyleRole.Segment),
        });

    private View Menu(Part.Choose choose, Seq<(Key Key, T Item)> offered, HashMap<T, Key> keyed, Context context) {
        Bound held = Held;
        View trigger = new Flex(PhysicalAxis.Horizontal,
            (held.Mixed
                ? Bound.Blank
                : choose.Chosen.Bind(static bound => bound.Value).Map(chosen => offered.Filter(entry => chosen.Holds(entry.Key))
                    .Map(static entry => entry.Item)).Filter(static chosen => !chosen.IsEmpty).Match(
                    Some: chosen => chosen.Count switch {
                        1 => chosen.Head.Map(Faced).IfNone(Bound.Blank),
                        _ => new Text(context.Format.Culture.TextInfo.Listed(chosen.Map(value => Face(value).Name))) { Role = TypeRole.Body, MaxLines = 1 },
                    },
                    None: static () => Bound.Blank)) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            new Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) {
            Key = new Key.Named("Menu").Under(held.Key),
            Align = UnitPoint.Leading,
            Style = new(StyleRole.Button) { States = held.Settable ? [] : [StyleState.Disabled] },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = held.Name, Help = held.Help },
        };
        return !held.Settable
            ? trigger
            : new Opening(
                trigger,
                new Lazy<View>(() => Query.Match<View>(
                    Some: query => new Fitted(
                        Listed(new Arrangement.List(), choose, offered, keyed, Search.Everything),
                        new Flex(PhysicalAxis.Vertical,
                            new TextField(query) { Form = ControlForm.Search, Clears = true },
                            Listed(new Arrangement.List(), choose, offered, keyed, query.Value.Map(Search.Of).IfNone(Search.Everything))) {
                            Gap = Gap.Row,
                        }) {
                        Along = PhysicalAxis.Vertical,
                    },
                    None: () => Listed(new Arrangement.List(), choose, offered, keyed, Search.Everything)))) {
                Trigger = new Trigger.Press(),
            };
    }

    private View Radio(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new Flex(PhysicalAxis.Vertical, offered.Map(entry => member(
            new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Checkmark) }, Faced(entry.Item)) { Align = UnitPoint.Center },
            entry.Key))) {
            Gap = Gap.Row,
        });

    private View Ring(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new Plotted(PlotPlane.Polar.Unit, offered.Map((entry, index) => new Pinned(
            new Vector2((float)index / int.Max(offered.Count, 1), (float)Fraction.MaxValue),
            member(Faced(entry.Item), entry.Key)))) {
            BoxSizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
        });

    private CollectionView<T> Listed(Arrangement arrangement, Part.Choose choose, Seq<(Key Key, T Item)> offered, HashMap<T, Key> keyed, Search find)
        => new(
            new Bound<Seq<T>>(Held.Key, Held.Name, Some(offered.Map(static entry => entry.Item)), _ => IO.fail<Unit>(Fault.Of(PresentationReason.Derived, Held.Key))),
            Face,
            value => keyed.Find(value).IfNone(() => new Key.Named(Face(value).Name))) {
            Arrangement = arrangement,
            Chosen = choose.Chosen,
            Hovered = choose.Hovered.Map<Func<Option<T>, IO<Unit>>>(hover => value => hover(value.Bind(keyed.Find))),
            Find = find.Terms.IsEmpty ? Find : find,
            Hover = Hover,
            Pictures = Pictures,
        };

    private View Faced(T value) {
        Item<T> item = Face(value);
        View face = item.Picture.Map(picture => LivePicture.Pictured(picture, Pictures)).IfNone(() => new Flex(PhysicalAxis.Horizontal,
            item.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(item.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + item.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center,
        });
        return face with { Spoken = Accessible.Derived with { Label = item.Name, Help = item.Note } };
    }

    // --- [SELECTION]

    private Seq<T> Choices
        => Value switch {
            Chosen<T>.One { Value.Domain: Domain<T>.Offered { Items: var items } } => items,
            Chosen<T>.One or Chosen<T>.Many => StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => toSeq(items.Map(static item => item.Item).OfType<T>()),
                StateShape.Cases { Instances: var instances } => toSeq(instances.OfType<T>()),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
            },
        };

    private Bound<Selection> Selected(HashMap<T, Key> keyed, HashMap<Key, T> valued)
        => Value switch {
            Chosen<T>.One { Value: var one } => one.Focused(value => Some<Selection>(new Selection.One(keyed.Find(value))),
                (_, chosen) => chosen.Lead.Bind(valued.Find).ToFin(Fault.Of(PresentationReason.Missing, chosen))),
            Chosen<T>.Many { Values: var many } => many.Focused(values => Some<Selection>(new Selection.Many(toSeq(values).Choose(keyed.Find))),
                (_, chosen) => toHashSet(chosen.Ordered.Choose(valued.Find))),
        };
}

public closed record Chosen<T> where T : notnull {
    public sealed record One(Bound<T> Value) : Chosen<T>;
    public sealed record Many(Bound<HashSet<T>> Values) : Chosen<T>;
}

public sealed record Toggle(Bound<bool> Value) : View.Component {
    private static readonly View s_spacer = new Layers { Style = new(StyleRole.Handle) { Opacity = Fraction.MinValue } };

    public ControlForm Form { get; init; } = ControlForm.Lever;
    public Option<Icon> Icon { get; init; }
    public Seq<View> Content { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        bool momentary = Form == ControlForm.Momentary;
        Check check = Check.Of(Value.Value);
        HashSet<StyleState> states = toHashSet(check.State.ToSeq()).Union(Value.Marks).Union(Value.Settable ? [] : [StyleState.Disabled]);
        (Seq<View> Face, StyleRole Role, AccessRole Spoken) shown = (momentary ? ControlForm.Button : Form).SwitchPartially(
            (Toggle: this, Check: check, States: states),
            @default: static (held, _) => (held.Toggle.Content.Add(new Layers(
                new Flex(PhysicalAxis.Horizontal, s_spacer, s_spacer),
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Handle) { States = held.States } }) {
                    Align = new UnitPoint(held.Check.Map(off: Fraction.MinValue, on: Fraction.MaxValue, mixed: Fraction.Half), Fraction.Half),
                    BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                }) {
                Style = new(StyleRole.Switch) { States = held.States },
            }), StyleRole.Label, AccessRole.Switch),
            check: static held => (Seq<View>(new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Checkmark) { States = held.States } }) {
                Align = UnitPoint.Center,
                Style = new(StyleRole.Toggle) { States = held.States },
            }) + held.Toggle.Content, StyleRole.Label, AccessRole.CheckBox),
            button: static held => (held.Toggle.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq() + held.Toggle.Content, StyleRole.Button, AccessRole.CheckBox));
        return new Flex(PhysicalAxis.Horizontal, shown.Face) {
            Align = UnitPoint.Center,
            Style = new(shown.Role) { States = states },
            Behavior = Behavior.None with {
                Part = Flipped(Value, Form),
            },
            Spoken = Accessible.Derived with { Role = momentary ? AccessRole.Button : shown.Spoken, Label = Value.Name, Help = Value.Help },
        };
    }

    internal static Option<Part> Flipped(Bound<bool> value, ControlForm form)
        => (value.Settable, form == ControlForm.Momentary) switch {
            (false, _) => None,
            (true, true) => Some<Part>(new Part.Press(static _ => unitIO) {
                Held = Some<Func<bool, IO<Unit>>>(down => value.Write(EditPhase.Commit, down)),
                Reset = value.Reset,
            }),
            (true, false) => Some<Part>(new Part.Press(_ => value.Write(EditPhase.Commit, !value.Value.IfNone(noneValue: false))) { Reset = value.Reset }),
        };
}
