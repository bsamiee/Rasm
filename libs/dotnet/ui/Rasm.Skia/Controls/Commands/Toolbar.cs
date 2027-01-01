using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SuperLinq;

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

public sealed record ToolbarStyle : Monoid<ToolbarStyle> {
    public static ToolbarStyle Empty { get; } = new();

    public Option<LabelPresentation> Labels { get; init; }
    public Option<OverflowBehavior> Overflow { get; init; }
    public Option<bool> CollapsesFromStart { get; init; }
    public Option<GroupPresentation> Grouping { get; init; }
    public Option<StyleLength> Gap { get; init; }
    public Option<UnitPoint> Align { get; init; }
    public Option<bool> UniformWidth { get; init; }

    public ToolbarStyle Combine(ToolbarStyle rhs)
        => new() {
            Labels = rhs.Labels | Labels,
            Overflow = rhs.Overflow | Overflow,
            CollapsesFromStart = rhs.CollapsesFromStart | CollapsesFromStart,
            Grouping = rhs.Grouping | Grouping,
            Gap = rhs.Gap | Gap,
            Align = rhs.Align | Align,
            UniformWidth = rhs.UniformWidth | UniformWidth,
        };
}

public sealed record Toolbar<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
    private sealed record Slot(CommandEntry<TState> Entry, bool Separated, CommandButton<TState> Button);

    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    public HashSet<Key> Pinned { get; init; }
    public HashSet<Key> Chosen { get; init; }
    public bool LivePreview { get; init; }

    public override View Build(BuildContext context) {
        ToolbarStyle stated = context.Style<ToolbarStyle>();
        LabelPresentation shown = stated.Labels.IfNone(LabelPresentation.Adaptive);
        OverflowBehavior overflow = stated.Overflow.IfNone(OverflowBehavior.Menu);
        GroupPresentation grouping = stated.Grouping.IfNone(GroupPresentation.Inline);
        StyleLength gap = stated.Gap.IfNone(Gap.Row);
        UnitPoint align = stated.Align.IfNone(UnitPoint.Start);
        bool even = stated.UniformWidth.IfNone(noneValue: false);
        Seq<Slot> slots = toSeq(CommandEntry<TState>.Shown(Rows, State, context).Bind(Expanded).Lag(1, (entry, prior) =>
            new Slot(entry, prior is not null && (entry.Scope, entry.Section) != (prior.Scope, prior.Section),
                new CommandButton<TState>(entry.Row, State, entry.Members, Badges, grouping) { LivePreview = LivePreview }))).Strict();
        Option<Interaction> hover = CommandAppearance.Hover(State, slots.Map(static slot => (slot.Entry.Key, slot.Button.Preview)), LivePreview);
        ElementStyle style = ElementStyle.Styled(StyleRole.Strip, new ViewStyle { Lengths = [(LengthProperty.Gap, gap)] });
        return (shown == LabelPresentation.Synchronized, Axis == PhysicalAxis.Horizontal) switch {
            (true, true) => Arranged(LabelPresentation.IconOnly, Seq(Inline(LabelPresentation.Labeled, wraps: false))),
            (true, false) => new Fitted(Arranged(LabelPresentation.Labeled), Arranged(LabelPresentation.IconOnly)) { Along = PhysicalAxis.Horizontal },
            (false, _) => Arranged(shown),
        };

        Seq<CommandEntry<TState>> Expanded(CommandEntry<TState> entry)
            => entry.Row is Group<TState> group && grouping.Map(inline: !group.Folded, separated: true, dropdown: false, split: false)
                ? entry.Members.Bind(Expanded) : [entry];

        View Arranged(LabelPresentation labels, Seq<View> wide = default) => overflow == OverflowBehavior.Menu
            ? Fit(wide + (even && !slots.IsEmpty ? Seq(Inline(labels, wraps: false)) : []), Overflowed(labels))
            : Fit(wide, Inline(labels, wraps: overflow == OverflowBehavior.Wrap));

        View Fit(Seq<View> first, View last)
            => first.Head.Map<View>(view => new Fitted(view, first.Tail.Add(last)) { Along = Axis }).IfNone(last);

        View Toolbar(View layout) => layout with {
            Style = style,
            Behavior = layout.Behavior with { Interaction = hover },
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = Axis },
        };

        View Overflowed(LabelPresentation labels) => Toolbar(new Overflowing(Axis, slots.Map(slot => Draw(slot, labels, withDivider: true)), hidden => Tabs.Overflow(() => {
            HashSet<Key> keys = toHashSet(hidden);
            Seq<CommandEntry<TState>> entries = slots.Choose(slot => keys.Contains(slot.Entry.Key) ? Some(slot.Entry) : None);
            return new Menu<TState>(Rows, State) { Badges = Badges, LivePreview = LivePreview }.Opened(entries);
        }, context.Format.Culture)) {
            FromStart = stated.CollapsesFromStart.IfNone(noneValue: false),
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
            View drawn = (slot.Button with { Labels = labels }).Drawn();
            View face = slot.Entry.In(Chosen)
                ? drawn.WithState(StyleState.Chosen) with { Accessibility = drawn.Accessibility.Combine(new() { Selected = true }) }
                : drawn;
            return withDivider && slot.Separated
                ? new Flex(Axis, Separator(key), face with { Key = None }) { Key = key, Gap = gap, Align = align }
                : face with { Key = key };
        }
    }

    internal static Toolbar<TState> Horizontal(Seq<Command<TState>> commands, Snapshot<TState> state)
        => new(commands.Map(static Row<TState> (command) => command), state) { Axis = PhysicalAxis.Horizontal };

    internal static Seq<Row<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state, bool descendants = false) {
        Seq<CommandEntry<TState>> entries = CommandEntry<TState>.Shown(rows, state);
        return (descendants ? entries.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static entry => entry.Members))) : entries)
            .Map(static entry => entry.Row);
    }

    internal static Seq<Command<Unit>> Listed(Seq<Command<TState>> commands, Snapshot<TState> state) {
        Seq<TState> targets = CommandState.Targets(state);
        return commands.Filter(command => targets.ForAll(command.Shown)).Bind(Actions);

        Seq<Command<Unit>> Actions(Command<TState> command) => CommandState.Resolve(command, state) switch {
            CommandState<TState>.Offered { Choices: var rows } => toSeq(rows.Bind(static row => row.Preorder()).OfType<Command<TState>>()).Bind(Actions),
            CommandState<TState>.Executable ready => [Offered(command, ready.Run)],
            CommandState<TState>.Refused refused => [Offered(command, refused.Reason)],
        };

        static Command<Unit> Offered(Command<TState> command, Fin<IO<Unit>> run)
            => new Command<Unit>.Run(_ => run) {
                Name = command.Name,
                Key = command.Key,
                Terms = command.Terms,
                Help = command.Help,
                Appearance = new DrawnAppearance { Icon = Some(command.Icon), Picture = command.Picture, Keys = command.Keys },
                Emphasis = command.Emphasis,
            };
    }
}

internal sealed record CommandEntry<TState>(Key Key, Row<TState> Row, Option<Key> Scope, Option<string> Section, Seq<CommandEntry<TState>> Members) where TState : notnull {
    internal Key Identity => Row.Key.IfNone(Key);

    internal bool In(HashSet<Key> keys) => keys.Contains(Key) || keys.Contains(Identity);

    internal static Seq<CommandEntry<TState>> Shown(Seq<Row<TState>> rows, Snapshot<TState> state, Option<BuildContext> context = default,
        Option<Key> scope = default, Option<string> section = default) {
        Seq<TState> targets = CommandState.Targets(state);
        HashMap<Key, Shortcut> shortcuts = context.Bind(static held => held.Layout).Bind(static layout => layout.Value).Map(static layout => layout.Keys).IfNone([]);
        return Entries(rows, scope, section);

        Seq<CommandEntry<TState>> Entries(Seq<Row<TState>> children, Option<Key> parent, Option<string> heading) {
            return children.Choose((index, row) => targets.ForAll(row.Shown) ? Entry(row, index) : None);

            Option<CommandEntry<TState>> Entry(Row<TState> row, int index) {
                Key identity = row.Key.IfNone(() => new Key.Position((uint)index));
                Key key = parent.Filter(outer => !identity.Within(outer)).Map(identity.Under).IfNone(identity);
                Row<TState> keyed = row.Key.IsSome ? row : row with { Key = key };
                Row<TState> shown = keyed.Key.Bind(shortcuts.Find).Fold(keyed, static (item, keys) => item.Styled(keys: keys));
                Seq<CommandEntry<TState>> members = row is Group<TState> or Field<TState> ? Entries(row.Children, key, row.Name || heading) : [];
                return row is Group<TState> && members.IsEmpty ? None : Some(new CommandEntry<TState>(key, shown, parent, heading, members));
            }
        }
    }
}
