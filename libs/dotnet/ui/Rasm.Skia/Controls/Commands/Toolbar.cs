using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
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

public sealed record Toolbar<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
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
    public StyleLength Gap { get; init; } = Styling.Gap.Row;
    public UnitPoint Align { get; init; }
    public bool LivePreview { get; init; }

    private CommandButton<TState> Buttons => new(State) { Badges = Badges, LivePreview = LivePreview };

    internal static Toolbar<TState> Horizontal(Seq<Command<TState>> commands, Snapshot<TState> state)
        => new(commands.Map(static Row<TState> (command) => command), state) { Axis = PhysicalAxis.Horizontal };

    public override View Drawn(Context context) {
        Seq<Slot> slots = Expanded(CommandEntry<TState>.Shown(Rows, State)).Map(entry => Prepared(entry.Entry, entry.Separated)).Strict();
        Part.Choose hover = CommandAppearance.Hover(State, slots.Map(static slot => (slot.Entry.Key, slot.Preview)), LivePreview);
        ElementStyle style = ElementStyle.Styled(StyleRole.Strip, new ViewStyle { Lengths = [(LengthProperty.Gap, Gap)] });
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
                            Key = Slots.Overflow,
                            Style = StyleRole.Button,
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
            .Map(command => (Command<Unit>)new Command<Unit>.Run(_ => CommandState.Resolve(command, state) switch {
                CommandState<TState>.Executable { Run: var run } => run,
                CommandState<TState>.Refused { Reason: var reason } => reason,
                CommandState<TState>.Offered => Fault.Of(SkiaReason.Missing, command.Key),
            }) {
                Name = command.Name,
                Key = command.Key,
                Terms = command.Terms,
                Help = command.Help,
                Appearance = new RowAppearance { Icon = Some(command.Icon), Keys = command.Keys },
                Emphasis = command.Emphasis,
            });

    private static Seq<Command<TState>> CommandsIn(Seq<Row<TState>> rows)
        => rows.Bind(static row => row switch {
            Command<TState> offered => Seq(offered),
            Group<TState> group => CommandsIn(group.Children),
            Field<TState> or Display<TState> => [],
        });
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
