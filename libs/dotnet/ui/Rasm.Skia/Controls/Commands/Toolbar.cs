using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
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

[Description("How the toolbars below a view use their room, stated by a theme, a panel or one toolbar")]
public sealed record ToolbarStyle : Monoid<ToolbarStyle> {
    public static ToolbarStyle Empty { get; } = new();

    public Option<LabelPresentation> Labels { get; init; }
    public Option<OverflowBehavior> Overflow { get; init; }
    public Option<CollapseEnd> CollapseFrom { get; init; }
    public Option<GroupPresentation> Grouping { get; init; }
    public Option<StyleLength> Gap { get; init; }
    public Option<UnitPoint> Align { get; init; }
    public Option<bool> UniformWidth { get; init; }

    public ToolbarStyle Combine(ToolbarStyle rhs)
        => new() {
            Labels = rhs.Labels | Labels,
            Overflow = rhs.Overflow | Overflow,
            CollapseFrom = rhs.CollapseFrom | CollapseFrom,
            Grouping = rhs.Grouping | Grouping,
            Gap = rhs.Gap | Gap,
            Align = rhs.Align | Align,
            UniformWidth = rhs.UniformWidth | UniformWidth,
        };
}

public sealed record Toolbar<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
    private sealed record Slot(CommandEntry<TState> Entry, bool Separated, Option<IO<Unit>> Preview, Func<LabelPresentation, View> Draw);

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    [Description("Rows that never move to the overflow menu")]
    public HashSet<Key> Pinned { get; init; }
    [Description("Rows drawn as the ones in use, which stay out of the overflow menu too")]
    public HashSet<Key> Chosen { get; init; }
    public bool LivePreview { get; init; }

    private CommandButton<TState> Buttons => new(State) { Badges = Badges, LivePreview = LivePreview };

    internal static Toolbar<TState> Horizontal(Seq<Command<TState>> commands, Snapshot<TState> state)
        => new(commands.Map(static Row<TState> (command) => command), state) { Axis = PhysicalAxis.Horizontal };

    public override View Build(BuildContext context) {
        ToolbarStyle stated = context.Style<ToolbarStyle>();
        LabelPresentation shown = stated.Labels.IfNone(LabelPresentation.Adaptive);
        OverflowBehavior overflow = stated.Overflow.IfNone(OverflowBehavior.Menu);
        GroupPresentation grouping = stated.Grouping.IfNone(GroupPresentation.Inline);
        StyleLength gap = stated.Gap.IfNone(Gap.Row);
        UnitPoint align = stated.Align.IfNone(UnitPoint.Start);
        bool even = stated.UniformWidth.IfNone(noneValue: false);
        Seq<Slot> slots = Expanded(CommandEntry<TState>.Shown(Rows, State), grouping).Map(entry => Prepared(entry.Entry, entry.Separated, grouping)).Strict();
        Interaction.Choose hover = CommandAppearance.Hover(State, slots.Map(static slot => (slot.Entry.Key, slot.Preview)), LivePreview);
        ElementStyle style = ElementStyle.Styled(StyleRole.Strip, new ViewStyle { Lengths = [(LengthProperty.Gap, gap)] });
        return (shown == LabelPresentation.Synchronized, Axis == PhysicalAxis.Horizontal) switch {
            (true, true) => Arranged(LabelPresentation.IconOnly, Seq(Inline(LabelPresentation.Labeled, wraps: false))),
            (true, false) => new Fitted(Arranged(LabelPresentation.Labeled), Arranged(LabelPresentation.IconOnly)) { Along = PhysicalAxis.Horizontal },
            (false, _) => Arranged(shown),
        };

        View Arranged(LabelPresentation labels, Seq<View> wide = default) => overflow == OverflowBehavior.Menu
            ? Fit(wide + (even && !slots.IsEmpty ? Seq(Inline(labels, wraps: false)) : []), Overflowed(labels))
            : Fit(wide, Inline(labels, wraps: overflow == OverflowBehavior.Wrap));

        View Fit(Seq<View> first, View last)
            => first.Head.Map<View>(view => new Fitted(view, first.Tail.Add(last)) { Along = Axis }).IfNone(last);

        View Toolbar(View layout) => layout with {
            Style = style,
            Behavior = layout.Behavior with { Interaction = hover.Hovered.IsSome ? Some<Interaction>(hover) : None },
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = Axis },
        };

        View Overflowed(LabelPresentation labels) => Toolbar(new Overflowing(Axis, slots.Map(slot => Draw(slot, labels, withDivider: true)), hidden => Tabs.Overflow(() => {
            HashSet<Key> keys = toHashSet(hidden);
            return Buttons.Menu(CommandState.GroupedBySection(slots.Filter(slot => keys.Contains(slot.Entry.Key))
                .Map(static slot => (slot.Entry.Scope, slot.Entry.Section, slot.Entry.Row))));
        }, context.Format.Culture)) {
            From = stated.CollapseFrom.IfNone(CollapseEnd.End),
            Align = align,
            Kept = toHashSet(slots.Filter(slot => slot.Entry.In(Pinned) || slot.Entry.In(Chosen)).Map(static slot => slot.Entry.Key)),
        });

        View Inline(LabelPresentation labels, bool wraps) {
            bool uniform = even && !wraps && !slots.IsEmpty;
            Sizing share = uniform ? new Sizing.Share(Fraction.Clamped(1f / slots.Count)) : Sizing.Content;
            Seq<(View View, Sizing Track)> items = slots.Bind(slot => {
                View face = Draw(slot, labels, withDivider: false);
                (View View, Sizing Track) control = (uniform ? face.Stretched(PhysicalAxis.Horizontal) : face, share);
                return slot.Separated ? Seq((View: Separator(slot.Entry.Key), Track: Sizing.Content), control) : Seq(control);
            }).Strict();
            return Toolbar(uniform
                ? Axis.Map<View>(
                    horizontal: new Grid(new Tracks(items.Map(static item => item.Track)), items.Map(static item => item.View)) { Align = align },
                    vertical: new Grid(new Tracks(Sizing.Fill), items.Map(static item => Seq(item.View))) { Align = align })
                : new Flex(Axis, items.Map(static item => item.View)) { Align = align, Wraps = wraps });
        }

        View Separator(Key key) => Divider(Axis) with { Key = new Key.Named(nameof(StyleRole.Divider)).Under(key) };

        View Draw(Slot slot, LabelPresentation labels, bool withDivider) {
            Key key = slot.Entry.Key;
            View drawn = slot.Draw(labels);
            View face = slot.Entry.In(Chosen)
                ? drawn.WithState(StyleState.Chosen) with { Accessibility = drawn.Accessibility.Combine(new() { Selected = true }) }
                : drawn;
            return withDivider && slot.Separated
                ? new Flex(Axis, Separator(key), face with { Key = None }) { Key = key, Gap = gap, Align = align }
                : face with { Key = key };
        }
    }

    // --- [ITEMS]

    private Seq<(CommandEntry<TState> Entry, bool Separated)> Expanded(Seq<CommandEntry<TState>> rows, GroupPresentation grouping)
        => rows.Fold((Items: Seq<(CommandEntry<TState> Entry, bool Separated)>(), LastGroup: false), (held, entry)
            => entry.Row is Group<TState> group && grouping.Map(inline: !group.Folded, separated: true, dropdown: false, split: false)
                ? Expanded(entry.Members(group, State), grouping) switch {
                    { IsEmpty: true } => held,
                    var nested => (Items: held.Items + nested.Map((item, index) => (item.Entry, Separated: index is 0 ? !held.Items.IsEmpty : item.Separated)), LastGroup: true),
                }
                : (Items: held.Items.Add((entry, held.LastGroup)), LastGroup: false)).Items;

    private Slot Prepared(CommandEntry<TState> entry, bool separated, GroupPresentation grouping) {
        Option<string> badge = State.Targets.Head.Bind(target => Badges(target, entry.Identity));
        return entry.Row switch {
            Command<TState> command => Action(command, CommandState.Resolve(command, State)),
            Field<TState> or Display<TState> => new(entry, separated, None, labels => Badged(Labeled(labels).Drawn(entry.Row))),
            Group<TState> group => Grouped(group),
        };

        CommandButton<TState> Labeled(LabelPresentation labels) => Buttons with { Labels = labels };

        Slot Action(Command<TState> command, CommandState<TState> resolved) => new(entry, separated, resolved.PreviewAction, labels => Labeled(labels).Action(command, resolved, badge));

        View Badged(View control) => badge.Map<View>(mark => new Layers(control with {
            Key = None,
            Accessibility = control.Accessibility with { Label = AccessibilityProperties.Joined(Seq(control.Accessibility.Label || entry.Row.Name, Some(mark)).Somes()) },
        }, CommandAppearance.Overlay(mark)) { BoxSizing = control.BoxSizing }).IfNone(control);

        Slot Grouped(Group<TState> group) {
            Seq<Row<TState>> members = entry.Members(group, State).Map(static child => child.Row).Strict();
            return (grouping.Map(inline: group.Name.IsNone, separated: false, dropdown: false, split: true) ? Buttons.Lead(members) : None).Match(
                Some: lead => new Slot(entry, separated, lead.State.Preview, labels => {
                    View leading = Labeled(labels).Action(lead.Command, lead.State, badge);
                    return Buttons.Held(group, lead.Command, members, grouping == GroupPresentation.Split
                        ? new Flex(PhysicalAxis.Horizontal, leading, new Opening(CommandAppearance.Chevron(90f), () => Buttons.Menu(members)) {
                            Key = Slots.Overflow,
                            Style = StyleRole.Button,
                            Accessibility = CommandAppearance.Spoken(group with { Name = group.Name || lead.Command.Name }, AccessibilityRole.MenuButton, None, None),
                        }) { Align = UnitPoint.Center }
                        : leading);
                }),
                None: () => new Slot(entry, separated, None, labels => Labeled(labels).Opened(group, members, badge)));
        }
    }

    // --- [COMMANDS]

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state)
        => CommandEntry<TState>.Shown(rows, state).Map(static entry => entry.Row);

    internal static Seq<Command<Unit>> Listed(Seq<Command<TState>> commands, Snapshot<TState> state)
        => commands.Filter(command => CommandState.Targets(state).ForAll(command.Shown))
            .Bind(command => CommandState.ChoicesFor(command, state).Map(static rows => toSeq(rows.Bind(static row => row.Preorder()).OfType<Command<TState>>())).IfNone([command]))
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
}

internal readonly record struct CommandEntry<TState>(Key Key, Row<TState> Row, Option<Key> Scope, Option<string> Section) where TState : notnull {
    internal Key Identity => Row.Key.IfNone(Key);

    internal bool In(HashSet<Key> keys) => keys.Contains(Key) || keys.Contains(Identity);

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
