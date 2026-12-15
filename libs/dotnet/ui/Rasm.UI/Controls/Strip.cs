using System.Globalization;
using Rasm.Traversals;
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

public sealed record Strip<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new View.Overflowing(Axis, Shown(Rows, State).Map(Button),
            hidden => new View.Opening(Glyphed(new View.Layers { Style = new(StyleRole.Overflow) }), new Lazy<View>(() => new Menu<TState>(Shown(Rows, State).Filter(row => hidden.Exists(key => key == row.Key)), State)))) {
            Style = new(StyleRole.Strip),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };

    private View Button(Row<TState> row)
        => Badged(row, Described(row, row switch {
            Field<TState, bool> flag => Flagged(flag, flag.Member.In(State)),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Offering(command, State).Fold(Pressing(command, Ran(command, State)), (face, offered) => new View.Opening(face, new Lazy<View>(() => new Menu<TState>(offered, State)))),
            Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new View.Layers()),
            Group<TState> group => Divided(group),
        })) with {
            Key = row.Key,
        };

    private static View Described(Row<TState> row, View control)
        => control with {
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Helped(row.Help, row.Keys) },
        };

    private View Badged(Row<TState> row, View control)
        => State.Targets.Head.Bind(state => Badges(state, row.Key)).Match(
            Some: badge => (View)new View.Layers(control, new View.Stack(PhysicalAxis.Horizontal, new View.Text(badge) { Style = new(StyleRole.Badge) }) { Align = new UnitPoint(Fraction.MaxValue, Fraction.MinValue) }.Grown) {
                Spoken = control.Spoken.Combine(Accessible.Derived with { Label = string.Join(' ', row.Name.ToSeq().Add(badge)) }),
            },
            None: () => control);

    private static View Flagged(Field<TState, bool> flag, Bound<bool> bound)
        => Glyphed(Glyph(flag)) with {
            Style = new(StyleRole.Button) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : bound.Settable ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = Toggle.Flipped(bound) },
            Spoken = Accessible.Derived with { Role = AccessRole.CheckBox, Expanded = bound.Value },
        };

    private static View Pressing(Command<TState> command, Fin<Option<IO<Unit>>> ran)
        => Glyphed(Glyph(command)) with {
            Style = new(StyleRole.Button) { States = Emphasized(command) + (ran.IsFail ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Bind(static run => run).Map(static effect => (Part)new Part.Press(_ => effect)),
                Help = ran.Match(Succ: static _ => Option<View>.None, Fail: reason => Helped(Some(reason.Message), command.Keys)),
            },
        };

    private View Divided(Group<TState> group)
        => group.Rows.Choose(static Option<Command<TState>> (row) => row switch {
            Command<TState> command => Some(command),
            Field<TState> or Display<TState> or Group<TState> => None,
        }).Head.Match(
            Some: first => new View.Opening(Pressing(first, Ran(first, State)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))) { Trigger = new Trigger.Held() },
            None: () => new View.Opening(Glyphed(Glyph(group)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))));

    private static View Glyphed(View face)
        => new View.Layers(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View Glyph(Row<TState> row) => Faced(row.Icon.Map(static icon => (View)new View.Glyph(icon)), row.Name.Map(static name => (View)new View.Text(name) { Role = TypeRole.Label }));

    private static View Faced(Option<View> icon, Option<View> label)
        => new View.Fitted(new View.Stack(PhysicalAxis.Horizontal, icon.ToSeq() + label.ToSeq()), (icon || label).IfNone(() => new View.Layers())) {
            Along = PhysicalAxis.Horizontal,
        };

    private static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => help.IsSome || keys.IsSome
            ? Some<View>(new View.Stack(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).ToSeq() + keys.Map(static chord => (View)new View.Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()))
            : None;

    // --- [ROWS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state) => rows.Filter(row => state.Targets.ForAll(row.Shown));

    // --- [COMMANDS]

    internal static Option<Error> Refusal(Command<TState> command, Snapshot<TState> state) => Ran(command, state).Match(Succ: static _ => Option<Error>.None, Fail: static error => error);

    internal static HashSet<StyleState> Emphasized(Command<TState> command)
        => command.Emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static Option<IO<Unit>> Run(Command<TState> command, Snapshot<TState> state) => Ran(command, state).ToOption().Bind(static run => run);

    internal static Option<Seq<Row<TState>>> Offering(Command<TState> command, Snapshot<TState> state) => state.Targets.Head.Bind(target => command.Read(new Offerings(target)));

    internal static Fin<Option<IO<Unit>>> Ran(Command<TState> command, Snapshot<TState> state)
        => state.Targets.Head.ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(command.Ready).Map(_ => command.Read(new Running(state)));

    private sealed record Offerings(TState Target) : CommandReader<TState, Option<Seq<Row<TState>>>> {
        public override Option<Seq<Row<TState>>> Read(Change<TState> change) => None;

        public override Option<Seq<Row<TState>>> Read(Effect<TState> effect) => None;

        public override Option<Seq<Row<TState>>> Read<T>(Offer<TState, T> offer)
            => Some(offer.Offered(Target)
                .Map(value => (Value: value, Face: offer.Face(Target, value)))
                .Map(offered => (Row<TState>)new Change<TState>(held => offer.Apply(held, offered.Value)) { Name = offered.Face.Name, Icon = offered.Face.Icon, Help = offered.Face.Note }));
    }

    private sealed record Running(Snapshot<TState> State) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Change<TState> change)
            => Some(State.Edited(Property.Of<TState, TState>(static held => held) with { Key = change.Key, Name = change.Name.IfNone(string.Empty) }, new Edit<TState>(EditPhase.Commit, change.Apply)));

        public override Option<IO<Unit>> Read(Effect<TState> effect) => State.Targets.Traverse(effect.Run).As().ToOption().Map(static runs => runs.MapM(static run => run).Map(static _ => unit));

        public override Option<IO<Unit>> Read<T>(Offer<TState, T> offer) => None;
    }
}

public sealed record Menu<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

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
            new View.Scroll(PhysicalAxis.Vertical, new Part.Choose(headed.Map(static entry => entry.Key), None) {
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
            Behavior = Behavior.None with {
                Part = Strip<TState>.Run(command, State).Map(static run => (Part)new Part.Press(_ => run)),
                Help = refusal.Map(static reason => (View)new View.Text(reason.Message) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = command.Name, Help = refusal.Map(static reason => reason.Message), Shortcut = command.Keys },
        };
    }

    private static View Checked(Field<TState, bool> flag, Bound<bool> bound, Search found, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Checkmark) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : [] } }, Labeled(flag, found, culture)) {
            Style = new(StyleRole.ListRow) { States = bound.Settable ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = Toggle.Flipped(bound) },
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

    // --- [PREVIEW]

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
