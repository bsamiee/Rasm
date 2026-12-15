using System.Globalization;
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
    private static readonly Property<TState> s_previewed = Property.Of<TState, TState>(static state => state) with { Key = new Key.Named(nameof(Preview)) };

    public Option<Bound<string>> Query { get; init; }
    public Seq<Key> Recent { get; init; }
    public Func<Key, Option<View>> Preview { get; init; } = static _ => None;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        Search found = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);
        Seq<Entry> entries = Found(found, culture, Listed(Rows, None));
        Seq<Entry> headed = entries.Map((entry, index) => entry with { Heads = entry.Section.IsSome && entries.At(index - 1).Bind(static prior => prior.Section) != entry.Section }).Strict();
        HashMap<Key, Entry> keyed = toHashMap(headed.Map(static entry => (entry.Key, entry)));
        View list = new View.Layers(
            Optional(headed.MaxBy(static entry => entry.Row.Name.Map(static name => name.Length).IfNone(0) + entry.Row.Keys.Map(static keys => keys.Spelled.Length).IfNone(0)))
                .Map(widest => new View.Stack(PhysicalAxis.Horizontal, Labeled(widest.Row, found, culture), Keyed(widest.Row)) { Style = Style.None with { Opacity = Fraction.MinValue } })
                .IfNone(() => new View.Stack(PhysicalAxis.Horizontal)),
            new View.Scroll(PhysicalAxis.Vertical, new Part.Choose(headed.Filter(static entry => Runnable(entry.Row)).Map(static entry => entry.Key), Pressing(keyed)) {
                Hovered = Some<Func<Option<Key>, IO<Unit>>>(hovered => Hovering(keyed, hovered)),
            }.Listed(PhysicalAxis.Vertical, key => Entered(keyed[key], found, culture))).Grown);
        return new View.Stack(PhysicalAxis.Vertical,
            Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search }).ToSeq()
            + Seq(headed.Head.Bind(entry => Preview(entry.Key)).Map(pane => (View)new View.Fitted(new View.Stack(PhysicalAxis.Horizontal, list, pane), list)).IfNone(list))) {
            Style = new(StyleRole.Menu),
            Spoken = Accessible.Derived with { Role = AccessRole.Menu },
        };
    }

    // --- [ENTRIES]

    private Seq<Entry> Listed(Seq<Row<TState>> rows, Option<string> section)
        => Strip<TState>.Shown(rows, State).Bind(row => row switch {
            Group<TState> { Folded: false } group => Listed(group.Rows, group.Name || section),
            Group<TState> or Field<TState> or Command<TState> or Display<TState> => Seq(new Entry(row.Key, section, row)),
        });

    private Seq<Entry> Found(Search found, CultureInfo culture, Seq<Entry> entries)
        => found.Terms.IsEmpty
            ? Recent.Choose(key => entries.Find(entry => entry.Key == key)).Map(entry => entry with { Section = Messages.Of(typeof(View).Assembly).Write(culture, nameof(Recent)) })
                + entries.Filter(entry => !Recent.Exists(key => key == entry.Key))
            : entries.Filter(entry => entry.Row.Name.Exists(name => found.Matches(name, culture)) || entry.Section.Exists(section => found.Matches(section, culture)));

    private View Entered(Entry entry, Search found, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Vertical,
            entry.Section.Filter(_ => entry.Heads).Map(static section => (View)new View.Text(section) { Role = TypeRole.Note, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }).ToSeq()
                .Add(Faced(entry, found, culture))) {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private View Faced(Entry entry, Search found, CultureInfo culture)
        => entry.Row switch {
            Field<TState, bool> flag => Checked(flag, flag.Member.In(State), found, culture),
            Field<TState> field => new View.Stack(PhysicalAxis.Horizontal, Labeled(entry.Row, found, culture), Form.Control(field, State)),
            Command<TState> command => Strip<TState>.Offering(command, State).Match(
                Some: offered => Opened(Labeled(entry.Row, found, culture), new Menu<TState>(offered, State)),
                None: () => Commanded(command, found, culture)),
            Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new View.Layers()),
            Group<TState> group => Opened(Labeled(entry.Row, found, culture), new Menu<TState>(group.Rows, State)),
        } with {
            Key = entry.Key,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private View Commanded(Command<TState> command, Search found, CultureInfo culture) {
        Option<Error> refusal = Strip<TState>.Refusal(command, State);
        return new View.Stack(PhysicalAxis.Horizontal, Labeled(command, found, culture), new View.Layers().Stretched(PhysicalAxis.Horizontal), Keyed(command)) {
            Style = new(StyleRole.ListRow) { States = Strip<TState>.Emphasized(command) + (refusal.IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with { Help = refusal.Map(static reason => (View)new View.Text(reason.Message) { Role = TypeRole.Note }) },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = command.Name, Help = refusal.Map(static reason => reason.Message), Shortcut = command.Keys },
        };
    }

    private static View Checked(Field<TState, bool> flag, Bound<bool> bound, Search found, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : [] } }, Labeled(flag, found, culture)) {
            Style = new(StyleRole.ListRow) { States = bound.Settable ? [] : [StyleState.Disabled] },
            Spoken = Accessible.Derived with { Role = AccessRole.CheckBox, Label = flag.Name, Expanded = bound.Value, Shortcut = flag.Keys },
        };

    private static View Opened(View face, Menu<TState> submenu)
        => new View.Opening(new View.Stack(PhysicalAxis.Horizontal, face, new View.Layers().Stretched(PhysicalAxis.Horizontal), new View.Layers { Style = new(StyleRole.Chevron) }) {
            Style = new(StyleRole.ListRow),
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem },
        }, new Lazy<View>(() => submenu)) {
            Trigger = new Trigger.Hover(NodaTime.Duration.Zero),
            Side = new UnitPoint(Fraction.MaxValue, Fraction.MinValue),
        };

    private static View Labeled(Row<TState> row, Search found, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Horizontal,
            row.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + row.Name.Map(name => (View)new View.Text(found.Marked(name, culture)) { Role = TypeRole.Body, Layout = new TextLayout { MaxLines = 1 } }).ToSeq());

    private static View Keyed(Row<TState> row) => row.Keys.Map(static keys => (View)new View.Text(keys.Spelled) { Style = new(StyleRole.Keycap) }).IfNone(() => new View.Layers());

    // --- [CHOICE]

    private static bool Runnable(Row<TState> row)
        => row switch {
            Field<TState, bool> or Command<TState> => true,
            Field<TState> or Display<TState> or Group<TState> => false,
        };

    private Bound<Selection> Pressing(HashMap<Key, Entry> keyed)
        => new(s_menu, nameof(Menu<>), Some<Selection>(new Selection.One(None)), edit => edit.Phase == EditPhase.Commit
            ? edit.Change(new Selection.One(None)).ToOption().Bind(static chosen => chosen.Lead).Bind(keyed.Find).Bind(entry => Ran(entry.Row)).IfNone(unitIO)
            : unitIO) {
            Settable = true,
        };

    private Option<IO<Unit>> Ran(Row<TState> row)
        => row switch {
            Field<TState, bool> flag => flag.Member.In(State) switch {
                { Settable: true } bound => Some(bound.Write(EditPhase.Commit, !bound.Value.IfNone(false))),
                _ => None,
            },
            Command<TState> command => Strip<TState>.Run(command, State),
            Field<TState> or Display<TState> or Group<TState> => None,
        };

    private IO<Unit> Hovering(HashMap<Key, Entry> keyed, Option<Key> hovered)
        => hovered.Bind(keyed.Find)
            .Bind(Option<IO<Unit>> (entry) => entry.Row switch {
                Command<TState> command => command.Read(new Previewing(State)).Filter(_ => Strip<TState>.Refusal(command, State).IsNone),
                Field<TState> or Display<TState> or Group<TState> => None,
            })
            .IfNone(() => State.Edited(s_previewed, new Edit<TState>(EditPhase.Cancel, static state => state)));

    private sealed record Previewing(Snapshot<TState> State) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Change<TState> change) => Some(State.Edited(s_previewed, new Edit<TState>(EditPhase.Preview, change.Apply)));

        public override Option<IO<Unit>> Read(Effect<TState> effect) => None;

        public override Option<IO<Unit>> Read<T>(Offer<TState, T> offer) => None;
    }

    private sealed record Entry(Key Key, Option<string> Section, Row<TState> Row) {
        public bool Heads { get; init; }
    }
}
