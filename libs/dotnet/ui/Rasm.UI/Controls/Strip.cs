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

    public override View Drawn(Context context) {
        Seq<Row<TState>> shown = Shown(Rows, State).Strict();
        return new Overflowing(Axis, shown.Map(Button),
            hidden => new Opening(Glyphed(new Layers { Style = new(StyleRole.Overflow) }),
                new Lazy<View>(() => new Menu<TState>(shown.Filter(row => hidden.Exists(key => key == row.Key)), State)))) {
            Style = new(StyleRole.Strip),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };
    }

    internal View Button(Row<TState> row)
        => Badged(row, Described(row, row switch {
            Field<TState, bool> flag => Flagged(flag, flag.Member.In(State)),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Offering(command, State).Fold<View>(Pressing(command, Ran(command, State)),
                (face, offered) => new Opening(face, new Lazy<View>(() => new Menu<TState>(offered, State)))),
            Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new Layers()),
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
        => State.Targets.Head.Bind(state => row.Key.Bind(key => Badges(state, key))).Match(
            Some: badge => new Layers(control, new Flex(PhysicalAxis.Horizontal,
                new Text(badge) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) { Align = UnitPoint.TopTrailing }.Grown()) {
                Spoken = control.Spoken.Combine(Accessible.Derived with { Label = string.Join(' ', row.Name.ToSeq().Add(badge)) }),
            },
            None: () => control);

    private static Toggle Flagged(Field<TState, bool> flag, Bound<bool> bound)
        => new(bound with { Settable = bound.Settable && bound.Refused.IsNone }) {
            Form = flag.Form.Exists(static form => form == ControlForm.Momentary) ? ControlForm.Momentary : ControlForm.Button,
            Content = [Faced(flag)],
            Behavior = Behavior.None with { Help = bound.Refused.Bind(reason => Helped(Some(reason.Message), flag.Keys)) },
            Spoken = Accessible.Derived with { Help = bound.Refused.Map(static reason => reason.Message) },
        };

    private static Layers Pressing(Command<TState> command, Fin<Option<IO<Unit>>> ran) {
        Option<Error> refusal = ran.Match(Succ: static _ => Option<Error>.None, Fail: static error => error);
        return Glyphed(Faced(command)) with {
            Style = new(StyleRole.Button) { States = Emphasized(command) + (refusal.IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Bind(identity).Map(static effect => (Part)new Part.Press(_ => effect)),
                Help = refusal.Bind(reason => Helped(Some(reason.Message), command.Keys)),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Help = refusal.Map(static reason => reason.Message) },
        };
    }

    private Opening Divided(Group<TState> group)
        => group.Rows.Choose(static Option<Command<TState>> (row) => row switch {
            Command<TState> command => Some(command),
            Field<TState> or Display<TState> or Group<TState> => None,
        }).Head.Match(
            Some: first => new Opening(Pressing(first, Ran(first, State)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))) { Trigger = new Trigger.Held() },
            None: () => new Opening(Glyphed(Faced(group)), new Lazy<View>(() => new Menu<TState>(group.Rows, State))));

    private static Layers Glyphed(View face)
        => new(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static Fitted Faced(Row<TState> row)
        => Faced(row.Icon.Map(static icon => (View)new Glyph(icon)), row.Name.Map(static name => (View)new Text(name) { Role = TypeRole.Label }));

    private static Fitted Faced(Option<View> icon, Option<View> label)
        => new(new Flex(PhysicalAxis.Horizontal, icon.ToSeq() + label.ToSeq()) { Align = UnitPoint.Center }, (icon || label).IfNone(static () => new Layers())) {
            Along = PhysicalAxis.Horizontal,
        };

    private static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => help.IsSome || keys.IsSome
            ? Some<View>(new Flex(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new Text(text) { Role = TypeRole.Note }).ToSeq()
                + keys.Map(static chord => (View)new Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()))
            : None;

    // --- [ROWS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state) => rows.Filter(row => state.Targets.ForAll(row.Shown));

    // --- [COMMANDS]

    internal static HashSet<StyleState> Emphasized(Command<TState> command)
        => command.Emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static Seq<Command<Unit>> Listed(Seq<Command<TState>> commands, Snapshot<TState> state)
        => commands
            .Bind(command => Offering(command, state).IfNone([command]).Choose(static row => row switch {
                Command<TState> offered => Some(offered),
                Field<TState> or Display<TState> or Group<TState> => None,
            }))
            .Map(command => (Command<Unit>)new Operation<Unit>(_ => Ran(command, state).Bind(run => run.ToFin(Fault.Of(UIReason.Missing, command.Key)))) {
                Name = command.Name,
                Terms = command.Terms,
                Help = command.Help,
                Icon = command.Icon,
                Keys = command.Keys,
                Emphasis = command.Emphasis,
            });

    internal static Option<IO<Unit>> Run(Command<TState> command, Snapshot<TState> state) => Ran(command, state).ToOption().Bind(identity);

    internal static Option<Seq<Row<TState>>> Offering(Command<TState> command, Snapshot<TState> state) => state.Targets.Head.Bind(target => command.Read(new Offerings(target)));

    internal static Fin<Option<IO<Unit>>> Ran(Command<TState> command, Snapshot<TState> state)
        => state.Targets.Head.ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(command.Ready).Map(_ => command.Read(new Running(state)));

    private sealed record Offerings(TState Target) : CommandReader<TState, Option<Seq<Row<TState>>>> {
        public override Option<Seq<Row<TState>>> Read(Update<TState> change) => None;

        public override Option<Seq<Row<TState>>> Read(Operation<TState> effect) => None;

        public override Option<Seq<Row<TState>>> Read<T>(Offer<TState, T> offer)
            => Some(offer.Offered(Target)
                .Map(value => (Value: value, Face: offer.Face(Target, value)))
                .Map(offered => (Row<TState>)new Update<TState>(held => offer.Apply(held, offered.Value)) {
                    Name = offered.Face.Name, Icon = offered.Face.Icon, Help = offered.Face.Note,
                }));
    }

    private sealed record Running(Snapshot<TState> State) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Update<TState> change)
            => Some(State.Edited(
                change.Name.Fold(change.Key.Fold(Property.Of<TState, TState>(static held => held), static (property, key) => property with { Key = key }),
                    static (property, name) => property with { Name = name }),
                new Edit<TState>(EditPhase.Commit, change.Apply)));

        public override Option<IO<Unit>> Read(Operation<TState> effect)
            => State.Targets.Traverse(effect.Effect).As().ToOption().Map(static runs => runs.MapM(static run => run).Map(static _ => unit));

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
        Seq<(Option<Key> Stated, Option<string> Section, Row<TState> Row)> listed = toSeq(Found(found, culture, Listed(Rows, None, found))
            .DistinctBy(static entry => entry.Stated.Map(static key => (object)key).IfNone(entry.Row)));
        Seq<Entry> headed = listed.Map((held, index) => new Entry(held.Stated.IfNone(() => new Key.Position((uint)index)), held.Section, held.Row) {
            Heads = held.Section.IsSome && listed.Take(index).Last.Bind(static prior => prior.Section) != held.Section,
        }).Strict();
        HashMap<Key, Entry> keyed = toHashMap(headed.Map(static entry => (entry.Key, entry)));
        Seq<Key> keys = headed.Map(static entry => entry.Key);
        Part.Choose choice = new(keys) {
            Hovered = Some<Func<Option<Key>, IO<Unit>>>(hovered => Hovering(keyed, hovered)),
        };
        View list = new Layers(
            Optional(headed.MaxBy(static entry => entry.Row.Name.Map(static name => name.Length).IfNone(0) + entry.Row.Keys.Map(static keys => keys.Spelled.Length).IfNone(0)))
                .Map(widest => new Flex(PhysicalAxis.Horizontal, Labeled(widest.Row, found, culture), Keyed(widest.Row)) { Style = Look.None with { Opacity = Fraction.MinValue } })
                .IfNone(() => new Flex(PhysicalAxis.Horizontal)),
            new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, keys, key => Entered(keyed[key], found, culture)) {
                Behavior = Behavior.None with { Part = choice },
            }).Grown());
        return new Flex(PhysicalAxis.Vertical,
            Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search }).ToSeq()
            + Seq(headed.Head.Bind(entry => Preview(entry.Key)).Map(pane => (View)new Fitted(new Flex(PhysicalAxis.Horizontal, list, pane), list)).IfNone(list))) {
            Style = new(StyleRole.Menu),
            Spoken = Accessible.Derived with { Role = AccessRole.Menu },
        };
    }

    // --- [ENTRIES]

    private Seq<(Option<Key> Stated, Option<string> Section, Row<TState> Row)> Listed(Seq<Row<TState>> rows, Option<string> section, Search found)
        => Strip<TState>.Shown(rows, State).Bind(row => row switch {
            Group<TState> group when !group.Folded || !found.Terms.IsEmpty => Listed(Interface<TState>.Members(group), group.Name || section, found),
            Group<TState> or Field<TState> or Command<TState> or Display<TState> => Seq((Stated: row.Key, Section: section, Row: row)),
        });

    private Seq<(Option<Key> Stated, Option<string> Section, Row<TState> Row)> Found(Search found, CultureInfo culture,
        Seq<(Option<Key> Stated, Option<string> Section, Row<TState> Row)> entries)
        => found.Terms.IsEmpty
            ? Recent.Choose(key => entries.Find(entry => entry.Stated == Some(key)))
                .Map(entry => entry with { Section = Messages.Of(typeof(View).Assembly).Write(culture, nameof(Recent)) })
                + entries.Filter(entry => !Recent.Exists(key => entry.Stated == Some(key)))
            : entries.Filter(entry => (entry.Row.Name.ToSeq() + entry.Section.ToSeq() + entry.Row.Help.ToSeq() + entry.Row.Terms).Exists(term => found.Matches(term, culture)));

    private Flex Entered(Entry entry, Search found, CultureInfo culture)
        => new(PhysicalAxis.Vertical,
            entry.Section.Filter(_ => entry.Heads)
                .Map(static section => (View)new Text(section) { Role = TypeRole.Note, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }).ToSeq()
                .Add(entry.Row switch {
                    Field<TState, bool> flag => Checked(flag, flag.Member.In(State), found, culture),
                    Field<TState> field => new Flex(PhysicalAxis.Horizontal, Labeled(entry.Row, found, culture), Form.Control(field, State)),
                    Command<TState> command => Strip<TState>.Offering(command, State).Match<View>(
                        Some: offered => Opened(Labeled(entry.Row, found, culture), new Menu<TState>(offered, State)),
                        None: () => Commanded(command, found, culture)),
                    Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new Layers()),
                    Group<TState> group => Opened(Labeled(entry.Row, found, culture), new Menu<TState>(group.Rows, State)),
                } with {
                    Key = entry.Key,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                })) {
            Key = entry.Key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private Flex Commanded(Command<TState> command, Search found, CultureInfo culture) {
        Fin<Option<IO<Unit>>> ran = Strip<TState>.Ran(command, State);
        Option<Error> refusal = ran.Match(Succ: static _ => Option<Error>.None, Fail: static error => error);
        return new(PhysicalAxis.Horizontal, Labeled(command, found, culture), new Layers().Stretched(PhysicalAxis.Horizontal), Keyed(command)) {
            Align = UnitPoint.Leading,
            Style = new(StyleRole.ListRow) { States = Strip<TState>.Emphasized(command) + (refusal.IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Bind(identity).Map(static run => (Part)new Part.Press(_ => run)),
                Help = refusal.Map(static reason => (View)new Text(reason.Message) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = command.Name, Help = refusal.Map(static reason => reason.Message), Shortcut = command.Keys },
        };
    }

    private static Flex Checked(Field<TState, bool> flag, Bound<bool> bound, Search found, CultureInfo culture)
        => new(PhysicalAxis.Horizontal,
            new Layers { Style = new(StyleRole.Checkmark) { States = bound.Value.Exists(static on => on) ? [StyleState.Chosen] : [] } }, Labeled(flag, found, culture)) {
            Align = UnitPoint.Leading,
            Style = new(StyleRole.ListRow) { States = bound.Settable && bound.Refused.IsNone ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with {
                Part = Toggle.Flipped(bound, flag.Form.IfNone(ControlForm.Check)),
                Help = bound.Refused.Map(static reason => (View)new Text(reason.Message) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.CheckBox,
                Label = flag.Name,
                Expanded = bound.Value,
                Shortcut = flag.Keys,
                Help = bound.Refused.Map(static reason => reason.Message),
            },
        };

    private static Opening Opened(View face, Menu<TState> submenu)
        => new(new Flex(PhysicalAxis.Horizontal, face, new Layers().Stretched(PhysicalAxis.Horizontal), new Layers { Style = new(StyleRole.Chevron) }) {
            Align = UnitPoint.Leading,
            Style = new(StyleRole.ListRow),
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem },
        }, new Lazy<View>(() => submenu)) {
            Trigger = new Trigger.Hover(NodaTime.Duration.Zero),
            Side = UnitPoint.TopTrailing,
        };

    private static Flex Labeled(Row<TState> row, Search found, CultureInfo culture)
        => new(PhysicalAxis.Horizontal,
            row.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + row.Name.Map(name => (View)new Text(found.Marked(name, culture)) { Role = TypeRole.Body, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Leading,
        };

    private static View Keyed(Row<TState> row) => row.Keys.Map(static keys => (View)new Text(keys.Spelled) { Style = new(StyleRole.Keycap) }).IfNone(static () => new Layers());

    // --- [PREVIEW]

    private IO<Unit> Hovering(HashMap<Key, Entry> keyed, Option<Key> hovered)
        => hovered.Bind(keyed.Find)
            .Bind(Option<IO<Unit>> (entry) => entry.Row switch {
                Command<TState> command => command.Read(new Previewing(State)).Filter(_ => Strip<TState>.Ran(command, State).IsSucc),
                Field<TState> or Display<TState> or Group<TState> => None,
            })
            .IfNone(() => State.Edited(s_previewed, new Edit<TState>(EditPhase.Cancel, static state => state)));

    private sealed record Previewing(Snapshot<TState> State) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Update<TState> change) => Some(State.Edited(s_previewed, new Edit<TState>(EditPhase.Preview, change.Apply)));

        public override Option<IO<Unit>> Read(Operation<TState> effect) => None;

        public override Option<IO<Unit>> Read<T>(Offer<TState, T> offer) => None;
    }

    private sealed record Entry(Key Key, Option<string> Section, Row<TState> Row) {
        public bool Heads { get; init; }
    }
}
