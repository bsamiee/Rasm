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
    public bool SynchronizedCollapse { get; init; }
    public bool UniformWidth { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<(Row<TState> Row, Key Key)> entries = Shown(Rows, State)
            .Map(static (row, index) => (Row: row, Key: (row.Key || row.Name.Map(static name => (Key)new Key.Named(name))).IfNone(() => new Key.Position((uint)index))))
            .Strict();
        View Item((Row<TState> Row, Key Key) entry, Option<bool> iconOnly)
            => Badged(entry.Row, entry.Key, Form.Button(entry.Row, State, iconOnly)) with { Key = entry.Key };
        View OverflowingRow(Option<bool> iconOnly)
            => new Overflowing(Axis, entries.Map(entry => Item(entry, iconOnly)),
                hidden => new Opening(Form.Glyphed(new Layers { Style = new(StyleRole.Overflow) }) with {
                    Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton },
                }, new Lazy<View>(() => new Menu<TState>(entries.Filter(entry => hidden.Exists(key => key == entry.Key)).Map(static entry => entry.Row), State))) {
                    Key = Editing.Key.Slot.Overflow,
                }) {
                Style = new(StyleRole.Strip),
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
            };
        if (!SynchronizedCollapse) {
            return OverflowingRow(None);
        }

        Seq<View> labeledViews = entries.Map(entry => Item(entry, Some(false))).Strict();
        View labeled = (UniformWidth && !entries.IsEmpty
            ? (View)new Grid(new Tracks(entries.Map(static _ => Sizing.Fill)), labeledViews)
            : new Flex(Axis, labeledViews) { Gap = Gap.Row }) with {
            Style = new(StyleRole.Strip),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };
        return entries.Exists(static entry => entry.Row.Icon.IsSome)
            ? new Fitted(labeled, OverflowingRow(Some(true))) { Along = Axis }
            : new Fitted(labeled, OverflowingRow(Some(false))) { Along = Axis };
    }

    private View Badged(Row<TState> row, Key key, View control)
        => State.Targets.Head.Bind(state => Badges(state, key)).Match(
            Some: badge => new Layers(control, new Flex(PhysicalAxis.Horizontal,
                new Text(badge) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) { Align = UnitPoint.TopTrailing }.Grown()) {
                Spoken = control.Spoken.Combine(Accessible.Derived with { Label = string.Join(' ', row.Name.ToSeq().Add(badge)) }),
            },
            None: () => control);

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

    internal static Option<IO<Unit>> Run(Command<TState> command, Snapshot<TState> state, Option<Property<TState>> member = default) => Ran(command, state, member).ToOption().Bind(identity);

    internal static Option<Seq<Row<TState>>> Offering(Command<TState> command, Snapshot<TState> state) => state.Targets.Head.Bind(target => command.Read(new Offerings(target)));

    internal static Fin<Option<IO<Unit>>> Ran(Command<TState> command, Snapshot<TState> state, Option<Property<TState>> member = default)
        => state.Targets.IsEmpty ? Fault.Of(UIReason.Missing, typeof(TState)) : command.Read(new Running(state, member));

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

    private sealed record Running(Snapshot<TState> State, Option<Property<TState>> Member) : CommandReader<TState, Fin<Option<IO<Unit>>>> {
        public override Fin<Option<IO<Unit>>> Read(Update<TState> change)
            => State.Targets.Traverse(change.Ready).As().Map(_ => Some(State.Edited(
                Member.IfNone(() => new Property<TState, Unit>(change.Key.IfNone(Editing.Key.Slot.Handle), change.Name.IfNone(nameof(Update<>)), static _ => None)),
                new Edit<TState>(EditPhase.Commit, change.Apply))));

        public override Fin<Option<IO<Unit>>> Read(Operation<TState> effect) => State.Targets.Traverse(effect.Effect).As().Map(static runs => Some(runs.IterM(identity)));

        public override Fin<Option<IO<Unit>>> Read<T>(Offer<TState, T> offer) => State.Targets.Traverse(offer.Ready).As().Map(static _ => Option<IO<Unit>>.None);
    }
}

public sealed record ActionRow<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
    public ActionRow(Seq<Command<TState>> commands, Snapshot<TState> state)
        : this(commands.Map(static Row<TState> (command) => command), state) { }

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;
    public bool UniformWidth { get; init; }
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;

    public override View Drawn(Context context)
        => new Strip<TState>(Rows, State) {
            Axis = Axis,
            Badges = Badges,
            SynchronizedCollapse = true,
            UniformWidth = UniformWidth,
        }.Drawn(context);
}

public sealed record Menu<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {

    // --- [STATE]

    private static readonly Property<TState> s_previewed = new Property<TState, Unit>(new Key.Named(nameof(Preview)), nameof(Preview), static _ => None);

    public Option<Bound<string>> Query { get; init; }
    public Seq<Key> Recent { get; init; }
    public Func<Key, Option<View>> Preview { get; init; } = static _ => None;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        Search found = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);
        Seq<(Option<Key> Stated, Option<string> Section, Row<TState> Row)> listed = toSeq(Found(found, culture, Listed(Rows, None, found))
            .DistinctBy(static entry => entry.Stated.Map(static key => (object)key).IfNone(entry.Row))).Strict();
        Seq<Entry> headed = listed.Zip(Seq(Option<string>.None) + listed.Map(static entry => entry.Section),
            static (entry, prior) => (entry.Stated, Section: entry.Section.Filter(section => prior != Some(section)), entry.Row))
            .Map(static (entry, index) => new Entry(entry.Stated.IfNone(() => new Key.Position((uint)index)), entry.Section, entry.Row)).Strict();
        HashMap<Key, Entry> keyed = toHashMap(headed.Map(static entry => (entry.Key, entry)));
        Part.Choose choice = new(headed.Map(static entry => entry.Key)) {
            Hovered = Some<Func<Option<Key>, IO<Unit>>>(hovered => Hovering(keyed, hovered)),
        };
        View list = new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, headed.Map(entry => (View)Entered(entry, found, culture))) {
            Gap = Gap.Row,
            Behavior = Behavior.None with { Part = choice },
        }).Grown();
        return new Flex(PhysicalAxis.Vertical,
            Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search, Clears = true, PreserveOnBlur = true }).ToSeq()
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
            entry.Section
                .Map(static section => (View)new Text(section) { Role = TypeRole.Note, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }).ToSeq()
                .Add(entry.Row switch {
                    Field<TState, bool> flag => Checked(flag, flag.Member.In(State), found, culture),
                    Field<TState> field => new Flex(PhysicalAxis.Horizontal, Labeled(entry.Row, found, culture), Form.Control(field, State)),
                    Command<TState> command => Strip<TState>.Offering(command, State).Match<View>(
                        Some: offered => Opened(entry.Key, Labeled(entry.Row, found, culture), new Menu<TState>(offered, State)),
                        None: () => Commanded(command, found, culture)),
                    Display<TState> display => State.Targets.Head.Bind(state => display.View(state, None)).IfNone(() => new Layers()),
                    Group<TState> group => Opened(entry.Key, Labeled(entry.Row, found, culture), new Menu<TState>(group.Rows, State)),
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
            Spoken = Accessible.Derived with {
                Role = AccessRole.MenuItem,
                Label = command.Name,
                Help = refusal.Map(static reason => reason.Message),
                Shortcut = command.Keys,
                Validation = refusal.Map(static reason => new AccessValidation(true) { Message = reason.Message }),
            },
        };
    }

    private static Flex Checked(Field<TState, bool> flag, Bound<bool> bound, Search found, CultureInfo culture) {
        HashSet<StyleState> states = toHashSet(Check.Of(bound.Value).State.ToSeq()).Union(bound.Marks);
        Bound<bool> guarded = bound with { Settable = bound.Settable && bound.Refused.IsNone };
        return new(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Checkmark) { States = states } }, Labeled(flag, found, culture)) {
            Align = UnitPoint.Leading,
            Style = new(StyleRole.ListRow) { States = states.Union(guarded.Settable ? [] : [StyleState.Disabled]) },
            Behavior = Behavior.None with {
                Part = Toggle.Flipped(guarded, flag.Form.IfNone(ControlForm.Check)),
                Help = bound.Refused.Map(static reason => (View)new Text(reason.Message) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.CheckBox,
                Label = flag.Name,
                Shortcut = flag.Keys,
                Help = bound.Refused.Map(static reason => reason.Message),
                Validation = bound.Refused.Map(static reason => new AccessValidation(true) { Message = reason.Message }),
            },
        };
    }

    private static Opening Opened(Key entryKey, View face, Menu<TState> submenu)
        => new(new Flex(PhysicalAxis.Horizontal, face, new Layers().Stretched(PhysicalAxis.Horizontal), new Layers { Style = new(StyleRole.Chevron) }) {
            Key = new Key.Named("Trigger").Under(entryKey),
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

    private sealed record Entry(Key Key, Option<string> Section, Row<TState> Row);
}
