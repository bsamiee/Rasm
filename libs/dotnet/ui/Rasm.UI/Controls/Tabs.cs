using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Tabs(Seq<Key> Keys, Func<Key, Item<Key>> Face, Bound<Key> Chosen) : View.Component {

    // --- [STATE]

    private static readonly Key s_folded = new Key.Named("overflow");

    public Func<Key, bool> Enabled { get; init; } = static _ => true;
    public Option<Func<Key, View>> Content { get; init; }
    public Option<Bound<Seq<Key>>> Order { get; init; }
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (from content in Content from key in Chosen.Value select content(key)).Match(
            Some: page => (View)new View.Stack(Axis.Cross, Tablist, page.Grown) { Gap = Gap.Row }.Grown,
            None: () => Tablist);

    private View Tablist
        => (Keys.Exists(key => Face(key).Icon.IsSome)
            ? new View.Fitted(Tabbed(key => Faced(Face(key)), Stacked), Tabbed(key => Iconic(Face(key)), Overflowed))
            : Tabbed(key => Faced(Face(key)), Overflowed)).Stretched(Axis);

    private View Tabbed(Func<Key, View> face, Func<Seq<View>, View> container)
        => Choosing.Drawn(member => container(Keys.Map(key => member(Tab(key, face(key)), key)))) with {
            Style = new(StyleRole.TabList),
            Spoken = Accessible.Derived with { Role = AccessRole.TabList, Orientation = Axis },
        };

    private View Stacked(Seq<View> tabs) => new View.Stack(Axis, tabs) { Gap = Gap.Row };

    private View Overflowed(Seq<View> tabs)
        => new View.Overflowing(Axis, tabs, hidden => Overflow(hidden, Choosing with { Keys = hidden.Filter(Enabled) }, key => Faced(Face(key)))) {
            Kept = toHashSet((Chosen.Value.Filter(key => Keys.Exists(held => held == key)) || Keys.Head).ToSeq()),
        };

    private View Tab(Key key, View face)
        => new View.Stack(PhysicalAxis.Horizontal, face.Cons(Dismissed(key))) {
            Style = new(StyleRole.Tab) { States = Enabled(key) ? [] : [StyleState.Disabled] },
            Spoken = Accessible.Derived with { Role = AccessRole.Tab, Label = Face(key).Name },
        };

    private Seq<View> Dismissed(Key key)
        => Order.Filter(static order => order.Settable).Map(order => (View)new View.Layers {
            Style = new(StyleRole.Dismiss),
            Behavior = Behavior.None with { Part = new Part.Press(_ => order.Write(EditPhase.Commit, order.Value.IfNone(Keys).Filter(held => held != key))) },
        }).ToSeq();

    private Part.Choose Choosing
        => new(Keys.Filter(Enabled), Form.Focused(Chosen, Chosen.Key, Chosen.Name, static key => Some<Selection>(new Selection.One(Some(key))), (_, chosen) => chosen.Lead.ToFin(Fault.Of(UIReason.Missing, Chosen.Key)))) {
            Order = Order.Filter(_ => Keys.ForAll(Enabled)),
            Removable = Order.Exists(static order => order.Settable),
        };

    // --- [FACES]

    internal static View Faced(Item<Key> face)
        => new View.Stack(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + face.Section.Map(static section => (View)new View.Text(section) { Role = TypeRole.Note }).ToSeq()
            + Seq<View>(new View.Text(face.Name) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } })
            + Marked(face)
            + face.Note.Map(static note => (View)new View.Text(note) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }).ToSeq()) {
            Align = UnitPoint.Center,
        };

    private static View Iconic(Item<Key> face)
        => new View.Stack(PhysicalAxis.Horizontal, face.Icon.Map(static icon => (View)new View.Glyph(icon)).IfNone(() => new View.Text(face.Name) { Role = TypeRole.Label }).Cons(Marked(face))) {
            Align = UnitPoint.Center,
            Spoken = Accessible.Derived with { Label = face.Name },
        };

    private static Seq<View> Marked(Item<Key> face) => face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq();

    internal static View Overflow(Seq<Key> hidden, Part.Choose choose, Func<Key, View> row)
        => new View.Opening(new View.Layers(new View.Layers { Style = new(StyleRole.Overflow) }) { Style = new(StyleRole.Button) }, new Lazy<View>(() => choose.Drawn(member =>
            new View.Stack(PhysicalAxis.Vertical, hidden.Map(key => member(row(key) with { Spoken = Accessible.Derived with { Role = AccessRole.MenuItem } }, key))) {
                Style = new(StyleRole.Menu),
                Spoken = Accessible.Derived with { Role = AccessRole.Menu },
            }))) {
            Key = s_folded,
        };
}

public sealed record Step(Key Key, string Title, View Content) {
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<string> Summary { get; init; }
}

public sealed record Steps(Seq<Step> Pages, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Option<IO<Unit>> Cancelled { get; init; }

    private int Reach => int.Min(Pages.TakeWhile(static page => page.Valid.IsSucc).Count + 1, Pages.Count);

    public override View Drawn(Context context)
        => Current.Value.Bind(key => Pages.Map(static page => page.Key).Position(key)).Match(
            Some: at => (View)new View.Stack(PhysicalAxis.Vertical,
                new Tabs(Pages.Map(static page => page.Key), key => Marked(key, at, context), Current) {
                    Enabled = key => Pages.Map(static page => page.Key).Position(key).Exists(index => index < Reach),
                    Content = Some<Func<Key, View>>(key => Pages.Find(page => page.Key == key).Map(static page => page.Content).IfNone(() => new View.Layers())),
                },
                Footer(at, context)) {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            None: () => new View.Text(Fault.Of(UIReason.Missing, Current.Key).Message) { Role = TypeRole.Note, Style = Style.None with { States = [StyleState.Refused] } });

    private Item<Key> Marked(Key key, int at, Context context)
        => Pages.Map(static (page, index) => (Page: page, Index: index)).Find(held => held.Page.Key == key).Map(held => (Done: held.Index < at && held.Page.Valid.IsSucc, held.Page, held.Index) switch {
            (true, var page, _) => new Item<Key>(page.Title) { Note = page.Summary, Progress = new Progress.Done() },
            (false, var page, var index) => new Item<Key>(page.Title) { Section = (index + 1).ToString(context.Format.Culture) },
        }).IfNone(() => new Item<Key>(key.Identifier));

    private View Footer(int at, Context context)
        => new View.Stack(PhysicalAxis.Horizontal,
            Cancelled.Map(cancel => Button("Cancel", cancel, [], context)).ToSeq()
            + Pages.At(at - 1).Map(prior => Button("Back", Current.Write(EditPhase.Commit, prior.Key), [], context)).ToSeq()
            + Seq(Pages.At(at + 1).Match(
                Some: next => Button("Next", Current.Write(EditPhase.Commit, next.Key), Pages.At(at).Map(static page => page.Valid).IfNone(unit).IsFail ? [StyleState.Primary, StyleState.Disabled] : [StyleState.Primary], context),
                None: () => Button("Done", Finished, Pages.Traverse(static page => page.Valid).As().IsFail ? [StyleState.Primary, StyleState.Disabled] : [StyleState.Primary], context)))) {
            Align = new UnitPoint(Fraction.MaxValue, Fraction.Half),
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private static View Button(string word, IO<Unit> run, HashSet<StyleState> states, Context context)
        => new View.Layers(new View.Text(Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, word))) {
            Style = new(StyleRole.Button) { States = states },
            Behavior = Behavior.None with { Part = new Part.Press(_ => run) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
}

public sealed record Breadcrumbs(Seq<Key> Path, Func<Key, Item<Key>> Face, Func<Key, IO<Unit>> Pressed) : View.Component {
    private static readonly View s_separator = new View.Layers { Style = new(StyleRole.Chevron) };

    public override View Drawn(Context context)
        => new View.Overflowing(PhysicalAxis.Horizontal, Path.Map(Segment), hidden => new View.Stack(PhysicalAxis.Horizontal,
            Tabs.Overflow(hidden, new Part.Choose(hidden, None), key => Tabs.Faced(Face(key)) with {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
            }),
            s_separator)) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(Path.Head, Path.Last).Somes()),
            Style = Style.None with { States = [StyleState.Borderless] },
        };

    private View Segment(Key key)
        => new View.Stack(PhysicalAxis.Horizontal,
            Seq<View>(Tabs.Faced(Face(key)) with {
                Style = new(StyleRole.Button) { States = Path.Last == Some(key) ? [StyleState.Chosen] : [] },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
            })
            + (Path.Last == Some(key) ? [] : Seq(s_separator))) {
            Key = key,
        };
}

public sealed record Split(PhysicalAxis Along, Seq<View> Panes, Bound<Seq<Factor>> Weights) : View.Component {

    // --- [DRAWING]

    public override View Drawn(Context context) => Divided(Shared(Weighed.Sum(static weight => (float)weight)));

    private View Divided(View panes)
        => Panes.Count switch {
            > 1 => new Part.Drag<Seq<Factor>>(Weights with { Value = Weighed }, Grips.Divisions(Along)) {
                Ground = CursorShape.Default,
                Face = (_, _) => new View.Layers { Style = new(StyleRole.Grip) }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes),
            _ => panes,
        };

    private View Shared(float total)
        => new View.Stack(Along, Panes.Zip(Weighed, (pane, weight) => Sized(pane, Fraction.Clamped((float)weight / total))).Intersperse(View.Divider(Along)).Strict()) {
            Gap = Gap.Row,
        }.Grown;

    private View Sized(View pane, Fraction share)
        => pane with { Sizing = Along.Map(horizontal: pane.Sizing with { Width = new Sizing.Share(share) }, vertical: pane.Sizing with { Height = new Sizing.Share(share) }) };

    // --- [READS]

    private Seq<Factor> Weighed => Weights.Value.Filter(weights => weights.Count == Panes.Count).IfNone(() => Panes.Map(static _ => Factor.Unit));
}
