using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Choice<T>(Chosen<T> Value) : View.Component where T : notnull {
    public Option<ControlForm> Form { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item<T>.Named(unit, value);
    public Option<Bound<string>> Query { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    // --- [DRAWING]

    private Bound Held
        => Value switch {
            Chosen<T>.One { Value: var one } => one,
            Chosen<T>.Many { Values: var many } => many,
        };

    public override View Drawn(Context context) {
        Bound held = Held;
        Seq<(Key Key, T Item)> offered = Offered.IfNone(() => Choices).Map((item, index) => (Key: new Key.Ordinal((uint)index).Under(held.Key), Item: item)).Strict();
        HashMap<T, Key> keyed = toHashMap(offered.Map(static entry => (entry.Item, entry.Key)));
        Seq<Key> keys = offered.Map(static entry => entry.Key).Strict();
        Bound<Selection> selection = Selected(keyed, toHashMap(offered));
        Part.Choose choose = new(keys, selection) {
            Hovered = Some<Func<Option<Key>, IO<Unit>>>(hovered => hovered.Match(
                Some: key => selection.Edited(new Edit<Selection>(EditPhase.Preview, chosen => chosen.Pressed(keys, key, Value switch {
                    Chosen<T>.One => KeyModifiers.None,
                    Chosen<T>.Many => KeyModifiers.Primary,
                }, clicked: true))),
                None: () => selection.Edited(new Edit<Selection>(EditPhase.Cancel, static chosen => chosen)))),
        };
        View drawn = Value switch {
            Chosen<T>.Many { Values: var many } when Form.Exists(static form => form == ControlForm.Tokens)
                => new Tokens<T>(Controls.Form.Focused(many, many.Key, many.Name, static set => Some(toSeq(set)), static (_, listed) => FinSucc(toHashSet(listed)))) {
                    Offered = Some(offered.Map(static entry => entry.Item)),
                    Face = Face,
                },
            Chosen<T>.One or Chosen<T>.Many => Form.Match(
                Some: form => form switch {
                    var chosen when chosen == ControlForm.Menu => Menu(choose, offered, keyed, context),
                    var chosen when chosen == ControlForm.Radio => Radio(choose, offered),
                    var chosen when chosen == ControlForm.Ring => Ring(choose, offered),
                    _ => Fitted(choose, offered, keyed, context),
                },
                None: () => Arrangement.Match(
                    Some: arrangement => arrangement switch {
                        Interfaces.Arrangement.Form => Fitted(choose, offered, keyed, context),
                        Interfaces.Arrangement.Line => Segments(choose, offered),
                        Interfaces.Arrangement.Tabs or Interfaces.Arrangement.Icons or Interfaces.Arrangement.List or Interfaces.Arrangement.Outline
                            or Interfaces.Arrangement.Table or Interfaces.Arrangement.Frames or Interfaces.Arrangement.Gallery => Listed(arrangement, choose, offered, keyed, Search.Everything),
                    },
                    None: () => Fitted(choose, offered, keyed, context))),
        };
        return Reading.Marked(drawn, held) with { Sizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private View Fitted(Part.Choose choose, Seq<(Key Key, T Item)> offered, HashMap<T, Key> keyed, Context context)
        => new View.Fitted(Segments(choose, offered), Menu(choose, offered, keyed, context)) { Along = PhysicalAxis.Horizontal };

    private View Segments(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new View.Stack(PhysicalAxis.Horizontal, offered.Map(entry => member(Faced(entry.Item) with {
            Style = new(StyleRole.Button),
            Sizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / offered.Count)) },
        }, entry.Key))) {
            Style = new(StyleRole.Segment),
        });

    private View Menu(Part.Choose choose, Seq<(Key Key, T Item)> offered, HashMap<T, Key> keyed, Context context)
        => new View.Opening(
            new View.Stack(PhysicalAxis.Horizontal,
                choose.Selection.Bind(static bound => bound.Value).Map(chosen => offered.Filter(entry => chosen.Holds(entry.Key)).Map(static entry => entry.Item)).Filter(static chosen => !chosen.IsEmpty).Match(
                    Some: chosen => chosen.Count switch {
                        1 => chosen.Head.Map(Faced).IfNone(Reading.Dash),
                        _ => new View.Text(context.Format.Culture.TextInfo.Listed(chosen.Map(value => Face(value).Name))) { Role = TypeRole.Body, Layout = new() { MaxLines = 1 } },
                    },
                    None: static () => Reading.Dash) with { Sizing = BoxSizing.Content with { Width = Sizing.Fill } },
                new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) {
                Style = new(StyleRole.Button),
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            new Lazy<View>(() => Query.Match(
                Some: query => new View.Fitted(
                    Listed(new Interfaces.Arrangement.List(), choose, offered, keyed, Search.Everything),
                    new View.Stack(PhysicalAxis.Vertical,
                        new TextField(query) { Form = ControlForm.Search, Clears = true },
                        Listed(new Interfaces.Arrangement.List(), choose, offered, keyed, Search.Of(query.Value.IfNone("")))) {
                        Gap = Gap.Row,
                    }) {
                    Along = PhysicalAxis.Vertical,
                },
                None: () => Listed(new Interfaces.Arrangement.List(), choose, offered, keyed, Search.Everything)))) {
            Trigger = new Trigger.Press(),
        };

    private View Radio(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new View.Stack(PhysicalAxis.Vertical, offered.Map(entry => member(
            new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) }, Faced(entry.Item)) { Align = UnitPoint.Center },
            entry.Key))) {
            Gap = Gap.Row,
        });

    private View Ring(Part.Choose choose, Seq<(Key Key, T Item)> offered)
        => choose.Drawn(member => new View.Plotted(PlotPlane.Polar.Unit, offered.Map((entry, index) => new Pinned(
            new Vector2((float)index / int.Max(offered.Count, 1), (float)Fraction.MaxValue),
            member(Faced(entry.Item), entry.Key)))) {
            Sizing = BoxSizing.Content with { Aspect = PlotPlane.Polar.Unit.Aspect },
        });

    private View Listed(Arrangement arrangement, Part.Choose choose, Seq<(Key Key, T Item)> offered, HashMap<T, Key> keyed, Search find)
        => new Elements<T>(
            new Bound<Seq<T>>(Held.Key, Held.Name, Some(offered.Map(static entry => entry.Item)), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, Held.Key))),
            Face,
            value => keyed.Find(value).IfNone(() => new Key.Named(Face(value).Name))) {
            Arrangement = arrangement,
            Chosen = choose.Selection,
            Find = find,
            Pictures = Pictures,
        };

    private View Faced(T value) {
        Item<T> item = Face(value);
        View face = item.Picture.Map(picture => Elements<T>.Pictured(picture, Pictures)).IfNone(() => new View.Stack(PhysicalAxis.Horizontal,
            item.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + Seq<View>(new View.Text(item.Name) { Role = TypeRole.Body, Layout = new() { MaxLines = 1 } })
            + item.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note, Layout = new() { MaxLines = 1 } }).ToSeq()) {
            Align = UnitPoint.Center,
        });
        return face with { Spoken = Accessible.Derived with { Label = item.Name, Help = item.Note } };
    }

    // --- [SELECTION]

    private Seq<T> Choices
        => Value switch {
            Chosen<T>.One { Value.Domain: Domain<T>.Offered { Items: var items } } => items,
            Chosen<T>.One or Chosen<T>.Many => StateShape.Of<T>() switch {
                StateShape.Choice { Items: var items } => items.Choose(static item => item.Item is T offered ? Some(offered) : None),
                StateShape.Cases { Instances: var instances } => instances.Choose(static item => item is T offered ? Some(offered) : None),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional => [],
            },
        };

    private Bound<Selection> Selected(HashMap<T, Key> keyed, HashMap<Key, T> valued)
        => Value switch {
            Chosen<T>.One { Value: var one } => Controls.Form.Focused(one, one.Key, one.Name,
                value => Some<Selection>(new Selection.One(keyed.Find(value))),
                (_, chosen) => chosen.Lead.Bind(valued.Find).ToFin(Fault.Of(UIReason.Missing, chosen))),
            Chosen<T>.Many { Values: var many } => Controls.Form.Focused(many, many.Key, many.Name,
                values => Some<Selection>(new Selection.Many(toHashSet(toSeq(values).Choose(keyed.Find)))),
                (_, chosen) => FinSucc(toHashSet(valued.Filter((key, _) => chosen.Holds(key)).Values))),
        };
}

public closed record Chosen<T> where T : notnull {
    public sealed record One(Bound<T> Value) : Chosen<T>;
    public sealed record Many(Bound<HashSet<T>> Values) : Chosen<T>;
}

public sealed record Toggle(Bound<bool> Value) : View.Component {
    private static readonly View s_spacer = new View.Layers { Style = new(StyleRole.Handle) { Opacity = Fraction.MinValue } };

    public ControlForm Form { get; init; } = ControlForm.Switch;
    public Option<Icon> Icon { get; init; }
    public Seq<View> Content { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Check check = Check.Of(Value.Value);
        HashSet<StyleState> states = toHashSet(check.State.ToSeq()).Union(Reading.Marks(Value)).Union(Value.Settable ? [] : [StyleState.Disabled]);
        (Seq<View> Face, StyleRole Role, AccessRole Spoken) shown = Form switch {
            var form when form == ControlForm.Check
                => (Content.Cons(new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) { States = states } }) {
                    Align = UnitPoint.Center,
                    Style = new(StyleRole.Toggle) { States = states },
                }), StyleRole.Label, AccessRole.CheckBox),
            var form when form == ControlForm.Button
                => (Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq() + Content, StyleRole.Button, AccessRole.CheckBox),
            _ => (Content.Add(new View.Layers(
                new View.Stack(PhysicalAxis.Horizontal, s_spacer, s_spacer),
                new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Handle) { States = states } }) {
                    Align = new UnitPoint(check.Map(off: Fraction.MinValue, on: Fraction.MaxValue, mixed: Fraction.Half), Fraction.Half),
                    Sizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
                }) {
                Style = new(StyleRole.Switch) { States = states },
            }), StyleRole.Label, AccessRole.Switch),
        };
        return new View.Stack(PhysicalAxis.Horizontal, shown.Face) {
            Align = UnitPoint.Center,
            Style = new(shown.Role) { States = states },
            Behavior = Behavior.None with { Part = Flipped(Value) },
            Spoken = Accessible.Derived with { Role = shown.Spoken, Label = Value.Name, Help = Value.Help },
        };
    }

    internal static Option<Part> Flipped(Bound<bool> value)
        => value.Settable ? Some<Part>(new Part.Press(_ => value.Write(EditPhase.Commit, !value.Value.IfNone(false))) { Reset = value.Reset }) : None;
}
