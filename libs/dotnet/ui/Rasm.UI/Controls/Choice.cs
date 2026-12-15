using System.Numerics;
using Rasm.UI.Typography;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Choice<T>(Chosen<T> Value) : View.Component where T : notnull {
    private static readonly PlotPlane.Polar s_ring = new(new Axis.Periodic(AxisRange.Unit, 0, 0), Some<Axis>(new Axis.Linear(AxisRange.Unit)));

    public Option<ControlForm> Form { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item<T>.Named(unit, value);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Bound held = Value switch {
            Chosen<T>.One { Value: var one } => one,
            Chosen<T>.Many { Values: var many } => many,
        };
        Seq<T> offered = Offered.IfNone(() => Choices).Strict();
        Seq<Key> keys = offered.Map((_, index) => new Key.Ordinal((uint)index).Under(held.Key)).Strict();
        HashMap<Key, T> valued = toHashMap(keys.Zip(offered));
        Bound<Selection> selection = Selected(toHashMap(offered.Zip(keys)), valued);
        Part.Choose choose = new(keys, selection);
        View drawn = Value switch {
            Chosen<T>.Many { Values: var many } when Form.Exists(static form => form == ControlForm.Tokens)
                => new Tokens<T>(Controls.Form.Focused(many, many.Key, many.Name, static set => Some(toSeq(set)), static (_, listed) => FinSucc(toHashSet(listed)))) { Offered = offered, Face = Face },
            Chosen<T>.One or Chosen<T>.Many => Form.Match(
                Some: form => form switch {
                    var chosen when chosen == ControlForm.Menu => Menu(offered, keys, valued, selection, context),
                    var chosen when chosen == ControlForm.Radio => Radio(choose, offered, keys),
                    var chosen when chosen == ControlForm.Ring => Ring(choose, offered, keys),
                    _ => Fitted(choose, offered, keys, valued, selection, context),
                },
                None: () => Arrangement.Match(
                    Some: arrangement => Arranged(arrangement, choose, offered, keys, valued, selection, context),
                    None: () => Fitted(choose, offered, keys, valued, selection, context))),
        };
        return drawn with {
            Style = drawn.Style with { States = drawn.Style.States.Union(Reading.Marks(held)) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = drawn.Spoken with { Label = held.Name, Help = held.Help },
        };
    }

    private View Arranged(Arrangement arrangement, Part.Choose choose, Seq<T> offered, Seq<Key> keys, HashMap<Key, T> valued, Bound<Selection> selection, Context context)
        => arrangement switch {
            Interfaces.Arrangement.Form => Fitted(choose, offered, keys, valued, selection, context),
            Interfaces.Arrangement.Line => Segments(choose, offered, keys),
            Interfaces.Arrangement.Tabs => new Tabs(
                keys,
                key => valued.Find(key).Map(Face).Map(static item => new Item<Key>(item.Name) { Icon = item.Icon, Note = item.Note, Section = item.Section }).IfNone(() => new Item<Key>(key.Identifier)),
                Controls.Form.Focused(selection, selection.Key, selection.Name, static chosen => chosen.Lead, static (_, key) => FinSucc<Selection>(new Selection.One(Some(key))))),
            Interfaces.Arrangement.Icons or Interfaces.Arrangement.List or Interfaces.Arrangement.Outline or Interfaces.Arrangement.Table or Interfaces.Arrangement.Frames
                or Interfaces.Arrangement.Gallery => Listed(arrangement, offered, valued, selection),
        };

    private View Fitted(Part.Choose choose, Seq<T> offered, Seq<Key> keys, HashMap<Key, T> valued, Bound<Selection> selection, Context context)
        => new View.Fitted(Segments(choose, offered, keys), Menu(offered, keys, valued, selection, context)) { Along = PhysicalAxis.Horizontal };

    private View Segments(Part.Choose choose, Seq<T> offered, Seq<Key> keys)
        => choose.Drawn(member => new View.Stack(PhysicalAxis.Horizontal, offered.Zip(keys).Map(pair => member(Faced(pair.First) with {
            Style = new(StyleRole.Button),
            Sizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / offered.Count)) },
        }, pair.Second))) {
            Style = new(StyleRole.Segment),
        });

    private View Menu(Seq<T> offered, Seq<Key> keys, HashMap<Key, T> valued, Bound<Selection> selection, Context context)
        => new View.Opening(
            new View.Stack(PhysicalAxis.Horizontal,
                selection.Value.Map(chosen => keys.Filter(chosen.Holds).Choose(valued.Find)).Filter(static chosen => !chosen.IsEmpty).Match(
                    Some: chosen => chosen.Count switch {
                        1 => chosen.Head.Map(Faced).IfNone(Reading.Dash),
                        _ => new View.Text(context.Format.Culture.TextInfo.Listed(chosen.Map(value => Face(value).Name))) { Role = TypeRole.Body, Layout = new() { MaxLines = 1 } },
                    },
                    None: static () => Reading.Dash) with { Sizing = BoxSizing.Content with { Width = Sizing.Fill } },
                new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) {
                Style = new(StyleRole.Button),
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            new Lazy<View>(() => Listed(new Interfaces.Arrangement.List(), offered, valued, selection))) {
            Trigger = new Trigger.Press(),
        };

    private View Radio(Part.Choose choose, Seq<T> offered, Seq<Key> keys)
        => choose.Drawn(member => new View.Stack(PhysicalAxis.Vertical, offered.Zip(keys).Map(pair => member(
            new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) }, Faced(pair.First)) { Align = UnitPoint.Center },
            pair.Second))) {
            Gap = Gap.Row,
        });

    private View Ring(Part.Choose choose, Seq<T> offered, Seq<Key> keys)
        => choose.Drawn(member => new View.Plotted(s_ring, offered.Zip(keys).Map((pair, index) => new Pinned(
            new Vector2((float)index / int.Max(offered.Count, 1), (float)Fraction.MaxValue),
            member(Faced(pair.First), pair.Second)))) {
            Sizing = BoxSizing.Content with { Aspect = s_ring.Aspect },
        });

    private View Listed(Arrangement arrangement, Seq<T> offered, HashMap<Key, T> valued, Bound<Selection> selection) {
        HashMap<T, Key> keyed = toHashMap(valued.Map(static pair => (pair.Value, pair.Key)));
        return new Elements<T>(
            new Bound<Seq<T>>(selection.Key, selection.Name, Some(offered), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, selection.Key))),
            Face,
            value => keyed.Find(value).IfNone(() => new Key.Named(Face(value).Name))) {
            Arrangement = arrangement,
            Chosen = Some(selection),
        };
    }

    private View Faced(T value) {
        Item<T> item = Face(value);
        View face = item.Picture.Map(Elements<T>.Pictured).IfNone(() => new View.Stack(PhysicalAxis.Horizontal,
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
