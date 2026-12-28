using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class LabelPresentation {
    public static readonly LabelPresentation Adaptive = new();
    public static readonly LabelPresentation Labeled = new();
    public static readonly LabelPresentation IconOnly = new();
    public static readonly LabelPresentation Synchronized = new();
}

[SmartEnum]
public sealed partial class OverflowBehavior {
    public static readonly OverflowBehavior Menu = new();
    public static readonly OverflowBehavior Wrap = new();
    public static readonly OverflowBehavior None = new();
}

[SmartEnum]
public sealed partial class GroupPresentation {
    public static readonly GroupPresentation Inline = new();
    public static readonly GroupPresentation Separated = new();
    public static readonly GroupPresentation Dropdown = new();
    public static readonly GroupPresentation Split = new();
}

public sealed record Strip<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
    private sealed record Slot(CommandEntry<TState> Entry, bool Separated, Option<IO<Unit>> Preview, Func<Option<bool>, View> Draw);

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    public LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;

    public bool SynchronizedCollapse {
        get => Labels == LabelPresentation.Synchronized;
        init => Labels = value ? LabelPresentation.Synchronized
            : Labels.Map(adaptive: LabelPresentation.Adaptive, labeled: LabelPresentation.Labeled,
                iconOnly: LabelPresentation.IconOnly, synchronized: LabelPresentation.Adaptive);
    }

    public bool UniformWidth { get; init; }
    public OverflowBehavior Overflow { get; init; } = OverflowBehavior.Menu;
    public CollapseEnd CollapseFrom { get; init; } = CollapseEnd.End;
    public HashSet<Key> Pinned { get; init; }
    public GroupPresentation Grouping { get; init; } = GroupPresentation.Inline;
    public Gap Gap { get; init; } = Gap.Row;
    public UnitPoint Align { get; init; }
    public bool LivePreview { get; init; }

    private CommandButton<TState> Buttons => new(State) { Badges = Badges, LivePreview = LivePreview };

    internal static Strip<TState> Horizontal(Seq<Command<TState>> commands, Snapshot<TState> state)
        => new(commands.Map(static Row<TState> (command) => command), state) { Axis = PhysicalAxis.Horizontal };

    public override View Drawn(Context context) {
        Seq<Slot> slots = Expanded(CommandEntry<TState>.Shown(Rows, State)).Map(entry => Prepared(entry.Entry, entry.Separated)).Strict();
        Part.Choose hover = CommandAppearance.Hover(State, slots.Map(static slot => (slot.Entry.Key, slot.Preview)), LivePreview);
        Look style = Look.Styled(StyleRole.Strip, new ViewStyle { Lengths = [(LengthProperty.Gap, new Metric.Gaps(Gap))] });
        Option<bool> compact = Labels == LabelPresentation.Adaptive ? None : Some(Labels != LabelPresentation.Labeled);
        return (SynchronizedCollapse, Axis == PhysicalAxis.Horizontal) switch {
            (true, true) => Arranged(compact, Seq(Inline(icons: false, wraps: false))),
            (true, false) => new Fitted(Arranged(icons: false), Arranged(compact)) { Along = PhysicalAxis.Horizontal },
            (false, _) => Arranged(compact),
        };

        View Arranged(Option<bool> icons, Seq<View> wide = default) => Overflow == OverflowBehavior.Menu
            ? Fit(wide + (UniformWidth && !slots.IsEmpty ? Seq(Inline(icons, wraps: false)) : []), Overflowed(icons))
            : Fit(wide, Inline(icons, wraps: Overflow == OverflowBehavior.Wrap));

        View Fit(Seq<View> first, View last)
            => first.Head.Map<View>(view => new Fitted(view, first.Tail.Add(last)) { Along = Axis }).IfNone(last);

        View Toolbar(View layout) => layout with {
            Style = style,
            Behavior = layout.Behavior with { Part = hover.Hovered.IsSome ? Some<Part>(hover) : None },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = Axis },
        };

        View Overflowed(Option<bool> icons) => Toolbar(new Overflowing(Axis, slots.Map(slot => Draw(slot, icons, withDivider: true)), hidden => Tabs.Overflow(() => {
            HashSet<Key> keys = toHashSet(hidden);
            return Buttons.Menu(CommandState.GroupedBySection(slots.Filter(slot => keys.Contains(slot.Entry.Key))
                .Map(static slot => (slot.Entry.Scope, slot.Entry.Section, slot.Entry.Row))));
        }, context.Format.Culture)) {
            From = CollapseFrom,
            Align = Align,
            Kept = toHashSet(slots.Choose(slot => Pinned.Contains(slot.Entry.Identity) || Pinned.Contains(slot.Entry.Key) ? Some(slot.Entry.Key) : None)),
        });

        View Inline(Option<bool> icons, bool wraps) {
            bool uniform = UniformWidth && !wraps && !slots.IsEmpty;
            Sizing share = uniform ? new Sizing.Share(Fraction.Clamped(1f / slots.Count)) : Sizing.Content;
            Seq<(View View, Sizing Track)> items = slots.Bind(slot => {
                View face = Draw(slot, icons, withDivider: false);
                (View View, Sizing Track) control = (uniform ? face.Stretched(PhysicalAxis.Horizontal) : face, share);
                return slot.Separated ? Seq((View: Separator(slot.Entry.Key), Track: Sizing.Content), control) : Seq(control);
            }).Strict();
            return Toolbar(uniform
                ? Axis.Map<View>(
                    horizontal: new Grid(new Tracks(items.Map(static item => item.Track)), items.Map(static item => item.View)) { Align = Align },
                    vertical: new Grid(new Tracks(Sizing.Fill), items.Map(static item => Seq(item.View))) { Align = Align })
                : new Flex(Axis, items.Map(static item => item.View)) { Align = Align, Wraps = wraps });
        }

        View Separator(Key key) => Divider(Axis) with { Key = new Key.Named(nameof(StyleRole.Divider)).Under(key) };

        View Draw(Slot slot, Option<bool> icons, bool withDivider) {
            Key key = slot.Entry.Key;
            View face = slot.Draw(icons);
            return withDivider && slot.Separated
                ? new Flex(Axis, Separator(key), face with { Key = None }) { Key = key, Gap = Gap, Align = Align }
                : face with { Key = key };
        }
    }

    // --- [ITEMS]

    private Seq<(CommandEntry<TState> Entry, bool Separated)> Expanded(Seq<CommandEntry<TState>> rows)
        => rows.Fold((Items: Seq<(CommandEntry<TState> Entry, bool Separated)>(), LastGroup: false), (held, entry)
            => entry.Row is Group<TState> group && Grouping.Map(inline: !group.Folded, separated: true, dropdown: false, split: false)
                ? Expanded(entry.Members(group, State)) switch {
                    { IsEmpty: true } => held,
                    var nested => (Items: held.Items + nested.Map((item, index) => (item.Entry, Separated: index is 0 ? !held.Items.IsEmpty : item.Separated)), LastGroup: true),
                }
                : (Items: held.Items.Add((entry, held.LastGroup)), LastGroup: false)).Items;

    private Slot Prepared(CommandEntry<TState> entry, bool separated) {
        Option<string> badge = State.Targets.Head.Bind(target => Badges(target, entry.Identity));
        return entry.Row switch {
            Command<TState> command => Action(command, CommandState.Resolve(command, State)),
            Field<TState> or Display<TState> => new(entry, separated, None, icons => Badged(Labeled(icons).Drawn(entry.Row))),
            Group<TState> group => Grouped(group),
        };

        CommandButton<TState> Labeled(Option<bool> icons) => Buttons with { IconOnly = icons };

        Slot Action(Command<TState> command, CommandState<TState> resolved) => new(entry, separated, resolved.PreviewAction, icons => Labeled(icons).Action(command, resolved, badge));

        View Badged(View control) => badge.Map<View>(mark => new Layers(control with {
            Key = None,
            Spoken = control.Spoken with { Label = Accessible.Joined(Seq(control.Spoken.Label || entry.Row.Name, Some(mark)).Somes()) },
        }, CommandAppearance.Overlay(mark)) { BoxSizing = control.BoxSizing }).IfNone(control);

        Slot Grouped(Group<TState> group) {
            Seq<Row<TState>> members = entry.Members(group, State).Map(static child => child.Row).Strict();
            return (Grouping.Map(inline: group.Name.IsNone, separated: false, dropdown: false, split: true) ? Buttons.Lead(members) : None).Match(
                Some: lead => new Slot(entry, separated, lead.State.Preview, icons => {
                    View leading = Labeled(icons).Action(lead.Command, lead.State, badge);
                    return Buttons.Held(group, lead.Command, members, Grouping == GroupPresentation.Split
                        ? new Flex(PhysicalAxis.Horizontal, leading, new Opening(CommandAppearance.Chevron(90f), () => Buttons.Menu(members)) {
                            Key = Editing.Key.Slot.Overflow,
                            Style = new(StyleRole.Button),
                            Spoken = CommandAppearance.Spoken(group with { Name = group.Name || lead.Command.Name }, AccessRole.MenuButton, None, None),
                        }) { Align = UnitPoint.Center }
                        : leading);
                }),
                None: () => new Slot(entry, separated, None, icons => Labeled(icons).Opened(group, members, badge)));
        }
    }

    // --- [COMMANDS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state)
        => CommandEntry<TState>.Shown(rows, state).Map(static entry => entry.Row);

    internal static Seq<Command<Unit>> Listed(Seq<Command<TState>> commands, Snapshot<TState> state)
        => commands.Filter(command => CommandState.Targets(state).ForAll(command.Shown))
            .Bind(command => CommandState.ChoicesFor(command, state).Map(CommandsIn).IfNone([command]))
            .Map(command => (Command<Unit>)new Operation<Unit>(_ => CommandState.Resolve(command, state) switch {
                CommandState<TState>.Executable { Run: var run } => run,
                CommandState<TState>.Refused { Reason: var reason } => reason,
                CommandState<TState>.Offered => Fault.Of(SkiaReason.Missing, command.Key),
            }) {
                Name = command.Name,
                Key = command.Key,
                Terms = command.Terms,
                Help = command.Help,
                Icon = command.Icon,
                Keys = command.Keys,
                Emphasis = command.Emphasis,
            });

    private static Seq<Command<TState>> CommandsIn(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Command<TState> offered => Seq(offered),
            Group<TState> group => CommandsIn(group.Children),
            Field<TState> or Display<TState> => [],
        });
}

internal sealed record CommandButton<TState>(Snapshot<TState> State) where TState : notnull {
    internal Option<bool> IconOnly { get; init; }
    internal Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    internal bool LivePreview { get; init; } = true;

    internal View Drawn(Row<TState> row) {
        View control = row switch {
            Field<TState, bool> flag => Flagged(flag),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Action(command, CommandState.Resolve(command, State)),
            Display<TState> display => State.Targets.Head.Bind(target => display.View(target, None)).IfNone(View.Empty),
            Group<TState> group => Grouped(group, Strip<TState>.Shown(group.Children, State).Strict()),
        };
        return control with {
            Key = row.Key || control.Key || row.Name.Map(static Key (name) => new Key.Named(name)),
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Hinted(row, row.Help) },
        };

        Toggle Flagged(Field<TState, bool> flag) {
            Bound<bool> bound = flag.Member.In(State);
            Accessible refused = Reading.Refused(bound.Refused);
            return new(bound with { Settable = bound.Settable && bound.Refused.IsNone }) {
                Form = flag.Form == Some(ControlForm.Momentary) ? ControlForm.Momentary : ControlForm.Button,
                Content = [Faced(flag, None)],
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(refused.Help) },
                Spoken = refused,
            };
        }

        View Grouped(Group<TState> group, Seq<Row<TState>> members)
            => Lead(members).Match(Some: lead => Held(group, lead.Command, members, Action(lead.Command, lead.State)), None: () => Opened(group, members));
    }

    internal View Action(Row<TState> row, CommandState<TState> resolved, Option<string> badge = default) {
        HashSet<StyleState> states = CommandAppearance.Emphasized(row);
        Accessible spoken = CommandAppearance.Spoken(row, resolved is CommandState<TState>.Offered || row is Group<TState> ? AccessRole.MenuButton : AccessRole.Button,
            badge, resolved.Refusal);
        View face = Faced(row, badge);
        View control = resolved switch {
            CommandState<TState>.Offered { Choices: var choices } => new View.Opening(face, () => Menu(choices)),
            CommandState<TState>.Executable or CommandState<TState>.Refused => new View.Layers(face),
        };
        return control with {
            Style = new(StyleRole.Button) { States = resolved.IsEnabled ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Part = resolved.Action.Map<Part>(static run => new Part.Press(_ => run)), Help = Hinted(row, spoken.Help) },
            Spoken = spoken,
        };
    }

    // --- [GROUPS]

    internal Option<(Command<TState> Command, CommandState<TState>.Executable State)> Lead(Seq<Row<TState>> members)
        => toSeq(members.OfType<Command<TState>>()).Head
            .Bind(command => CommandState.Resolve(command, State) is CommandState<TState>.Executable ready ? Some((Command: command, State: ready)) : None);

    internal View Held(Group<TState> group, Command<TState> lead, Seq<Row<TState>> members, View owner)
        => new View.Opening(owner, () => Menu(members)) {
            Trigger = new Trigger.Held(),
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(group.Help || lead.Help) },
            Spoken = Accessible.Derived with { Label = group.Name || lead.Name, Help = group.Help || lead.Help, Shortcut = group.Keys || lead.Keys },
        };

    internal View Opened(Group<TState> group, Seq<Row<TState>> members, Option<string> badge = default)
        => Action(group, members.IsEmpty ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, group.Key)) : new CommandState<TState>.Offered(members), badge);

    internal Menu<TState> Menu(Seq<Row<TState>> rows) => new(rows, State) { Badges = Badges, LivePreview = LivePreview };

    // --- [FACES]

    private View Faced(Row<TState> row, Option<string> badge) {
        View face = CommandAppearance.Faced(CommandAppearance.Caption(row, static name => new View.Text(name) {
            Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half,
        }), IconOnly);
        return badge.Map<View>(mark => new View.Layers(face, CommandAppearance.Overlay(mark))).IfNone(face);
    }

    private Option<View> Hinted(Row<TState> row, Option<string> help) => CommandAppearance.HelpTip(help || row.Name.Filter(_ => IconOnly.IfNone(row.Icon.IsSome)));
}

internal readonly record struct CommandEntry<TState>(Key Key, Row<TState> Row, Option<Key> Scope, Option<string> Section) where TState : notnull {
    internal Key Identity => Row.Key.IfNone(Key);

    internal Seq<CommandEntry<TState>> Members(Group<TState> group, Snapshot<TState> state)
        => Shown(group.Children, state, Key, group.Name || Section);

    internal static Seq<CommandEntry<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state, Option<Key> scope = default, Option<string> section = default) {
        Seq<TState> targets = CommandState.Targets(state);
        return rows.Map((row, index) => {
            Key identity = row.Key.IfNone(() => new Key.Position((uint)index));
            Key key = scope.Filter(parent => !identity.Within(parent)).Map(identity.Under).IfNone(identity);
            return new CommandEntry<TState>(key, row.Key.IsSome ? row : row with { Key = key }, scope, section);
        }).Filter(entry => targets.ForAll(entry.Row.Shown));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CommandAppearance {
    internal static Seq<View> Caption<TState>(Row<TState> row, Func<string, View> label) where TState : notnull
        => row.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq() + row.Name.Map(label).ToSeq();

    internal static View Faced(Seq<View> parts, Option<bool> iconOnly) {
        return parts.Strict() is [var icon, _, ..] and var caption
            ? iconOnly.Match(Some: only => Line(only ? Seq(icon) : caption), None: () => new View.Fitted(Line(caption), Line([icon])) { Along = PhysicalAxis.Horizontal })
            : Line(parts);

        static View Line(Seq<View> views) => new View.Flex(PhysicalAxis.Horizontal, views) { Align = UnitPoint.Center };
    }

    internal static HashSet<StyleState> Emphasized(Emphasis emphasis)
        => emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static HashSet<StyleState> Emphasized<TState>(Row<TState> row) where TState : notnull => row is Command<TState> command ? Emphasized(command.Emphasis) : [];

    internal static Accessible Spoken<TState>(Row<TState> row, AccessRole role, Option<string> badge, Option<Error> refusal) where TState : notnull
        => Reading.Refused(refusal).Combine(Accessible.Derived with { Role = role, Label = Accessible.Joined(Seq(row.Name, badge).Somes()), Help = row.Help, Shortcut = row.Keys });

    internal static Option<View> HelpTip(Option<string> text) => text.Map<View>(static help => new View.Text(help) { Role = TypeRole.Note });

    internal static View Badge(string text) => new View.Text(text) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half };

    internal static View Overlay(string text) => new View.Flex(PhysicalAxis.Horizontal, Badge(text)) { Align = UnitPoint.TopTrailing }.Grown();

    internal static View Chevron(Option<float> turn)
        => new View.Layers { Style = Look.Styled(StyleRole.Chevron, new ViewStyle { Turn = turn }).WithState(StyleState.Changed) };

    internal static Part.Choose Hover<TState>(Snapshot<TState> state, Seq<(Key Key, Option<IO<Unit>> Preview)> items, bool live) where TState : notnull {
        Seq<(Key Key, IO<Unit> Apply)> actions = live ? items.Choose(static item => item.Preview.Map(preview => (item.Key, preview))).Strict() : [];
        HashMap<Key, IO<Unit>> previews = toHashMap(actions);
        return new(actions.Map(static action => action.Key)) {
            Hovered = !previews.IsEmpty || CommandState.PreviewHeld(state)
                ? Some<Func<Option<Key>, IO<Unit>>>(key => key.Bind(previews.Find).IfNone(() => CommandState.CancelPreview(state))) : None,
        };
    }
}
