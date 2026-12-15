using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Menu<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

    private static readonly Key s_menu = new Key.Named(nameof(Menu<>));
    private static readonly Key s_previewed = new Key.Named(nameof(Preview));

    public Option<Bound<string>> Query { get; init; }
    public Seq<Key> Recent { get; init; }
    public Func<Key, Option<View>> Preview { get; init; } = static _ => None;

    private Search Found => Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);

    // --- [DRAWING]

    public override View Drawn(Context context) => Listed(context, Shown(context, Entries(Rows, None)));

    private View Listed(Context context, Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries)
        => new View.Stack(PhysicalAxis.Vertical,
            Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search }).ToSeq()
            + Seq(Beside(entries.Head.Bind(entry => Preview(entry.Key)), new View.Layers(
                new View.Scroll(PhysicalAxis.Vertical, new Part.Choose(entries.Filter(static entry => Runnable(entry.Row)).Map(static entry => entry.Key), Pressing(entries)) {
                    Hovered = Some<Func<Option<Key>, IO<Unit>>>(hovered => Hovering(entries, hovered)),
                }.Listed(PhysicalAxis.Vertical, key => Entry(context, entries, key))).Grown,
                Widest(context, entries)))) {
            Style = new(StyleRole.Menu),
            Spoken = Accessible.Derived with { Role = AccessRole.Menu },
        };

private static View Beside(Option<View> preview, View list) => preview.Map(pane => (View)new View.Fitted(new View.Stack(PhysicalAxis.Horizontal, list, pane), list)).IfNone(list);

private View Widest(Context context, Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries)
    => entries.OrderByDescending(static entry => entry.Row.Name.Map(static name => name.Length).IfNone(0) + entry.Row.Keys.Map(static keys => keys.Spelled.Length).IfNone(0))
        .Select(entry => Faced(context, entry) with { Style = Style.None with { Opacity = Fraction.MinValue } })
        .FirstOrDefault(new View.Layers());

// --- [ENTRIES]

private Seq<(Key Key, Option<string> Section, Row<TState> Row)> Entries(Seq<Row<TState>> rows, Option<string> section)
    => Strip<TState>.Shown(rows, State).Bind(row => row switch {
        Group<TState> { Folded: false } group => Entries(group.Rows, group.Name || section),
        Group<TState> or Field<TState> or Command<TState> or Display<TState> => Seq((Key: Strip<TState>.Keyed(row), Section: section, Row: row)),
    });

private Seq<(Key Key, Option<string> Section, Row<TState> Row)> Shown(Context context, Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries)
    => Found.Terms.IsEmpty
        ? Recent.Choose(key => entries.Find(entry => entry.Key == key)).Map(entry => entry with { Section = Some(Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, nameof(Recent))) })
            + entries.Filter(entry => !Recent.Exists(key => key == entry.Key))
        : entries.Filter(entry => entry.Row.Name.Exists(name => Found.Matches(name, context.Format.Culture)) || entry.Section.Exists(section => Found.Matches(section, context.Format.Culture)));

private View Entry(Context context, Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries, Key key)
    => entries.Map(static (entry, index) => (Entry: entry, Index: index)).Find(held => held.Entry.Key == key).Map(held => new View.Stack(PhysicalAxis.Vertical,
        (held.Entry.Section.IsSome && entries.At(held.Index - 1).Map(static prior => prior.Section) != held.Entry.Section
            ? held.Entry.Section.Map(static section => (View)new View.Text(section) { Role = TypeRole.Note, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }).ToSeq()
            : [])
        .Add(Faced(context, held.Entry))) {
        Sizing = BoxSizing.Content with { Width = Sizing.Fill },
    }).IfNone(() => new View.Layers());

private View Faced(Context context, (Key Key, Option<string> Section, Row<TState> Row) entry)
    => entry.Row switch {
        Field<TState, bool> flag => Checked(flag, flag.Member.In(State)),
        Field<TState> field => new View.Stack(PhysicalAxis.Horizontal, Labeled(entry.Row), Form.Control(field, State)),
        Command<TState> command => Strip<TState>.Offering(command, State).Match(
            Some: offered => (View)Opened(Labeled(entry.Row), new Menu<TState>(offered, State)),
            None: () => Commanded(context, command)),
        Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new View.Layers()),
        Group<TState> group => Opened(Labeled(entry.Row), new Menu<TState>(group.Rows, State)),
    } with {
        Key = entry.Key,
        Sizing = BoxSizing.Content with { Width = Sizing.Fill },
    };

private View Commanded(Context context, Command<TState> command)
    => new View.Stack(PhysicalAxis.Horizontal,
        Seq(Labeled(command), new View.Layers().Stretched(PhysicalAxis.Horizontal))
        + command.Keys.Map(static keys => (View)new View.Text(keys.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()) {
        Style = new(StyleRole.ListRow) { States = Strip<TState>.Emphasized(command) + (Strip<TState>.Refusal(command, State).IsSome ? [StyleState.Disabled] : []) },
        Behavior = Behavior.None with { Help = Strip<TState>.Refusal(command, State).Map(static reason => (View)new View.Text(reason.Message) { Role = TypeRole.Note }) },
        Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = command.Name, Shortcut = command.Keys },
    };

private static View Checked(Field<TState, bool> flag, Bound<bool> bound)
    => new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : [] } }, Labeled(flag)) {
        Style = new(StyleRole.ListRow) { States = bound.Settable ? [] : [StyleState.Disabled] },
        Spoken = Accessible.Derived with { Role = AccessRole.CheckBox, Label = flag.Name, Expanded = bound.Value },
    };

private static View Opened(View face, Menu<TState> submenu)
    => new View.Opening(new View.Stack(PhysicalAxis.Horizontal, face, new View.Layers().Stretched(PhysicalAxis.Horizontal), new View.Layers { Style = new(StyleRole.Chevron) }) {
        Style = new(StyleRole.ListRow),
        Spoken = Accessible.Derived with { Role = AccessRole.MenuItem },
    }, new Lazy<View>(() => submenu)) {
        Trigger = new Trigger.Hover(NodaTime.Duration.Zero),
        Side = new UnitPoint(Fraction.MaxValue, Fraction.MinValue),
    };

private static View Labeled(Row<TState> row)
    => new View.Stack(PhysicalAxis.Horizontal,
        Strip<TState>.Icon(row).Map(static icon => (View)new View.Glyph(icon)).ToSeq()
        + row.Name.Map(static name => (View)new View.Text(name) { Role = TypeRole.Body, Layout = new TextLayout { MaxLines = 1 } }).ToSeq());

// --- [CHOICE]

private static bool Runnable(Row<TState> row)
    => row switch {
        Field<TState, bool> or Command<TState> => true,
        Field<TState> or Display<TState> or Group<TState> => false,
    };

private Bound<Selection> Pressing(Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries)
    => new(s_menu, nameof(Menu<>), Some<Selection>(new Selection.One(None)), edit => edit.Phase == EditPhase.Commit
        ? edit.Change(new Selection.One(None)).ToOption().Bind(static chosen => chosen.Lead).Bind(lead => entries.Find(entry => entry.Key == lead)).Bind(entry => Ran(entry.Row)).IfNone(unitIO)
        : unitIO) {
        Settable = true,
    };

private Option<IO<Unit>> Ran(Row<TState> row)
    => row switch {
        Field<TState, bool> flag => Toggled(flag.Member.In(State)),
        Command<TState> command => Strip<TState>.Run(command, State),
        Field<TState> or Display<TState> or Group<TState> => None,
    };

private static Option<IO<Unit>> Toggled(Bound<bool> bound) => bound.Settable ? Some(bound.Write(EditPhase.Commit, !bound.Value.IfNone(false))) : None;

private IO<Unit> Hovering(Seq<(Key Key, Option<string> Section, Row<TState> Row)> entries, Option<Key> hovered)
    => hovered.Bind(key => entries.Find(entry => entry.Key == key))
        .Bind(entry => entry.Row is Change<TState> change && Strip<TState>.Refusal(change, State).IsNone ? Some(State.Edited(Previewing, new Edit<TState>(EditPhase.Preview, change.Apply))) : None)
        .IfNone(() => State.Edited(Previewing, new Edit<TState>(EditPhase.Cancel, static state => state)));

private static Property<TState> Previewing => Property.Of<TState, TState>(static state => state) with { Key = s_previewed };
}
