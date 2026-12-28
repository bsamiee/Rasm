using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CommandButton<TState>(Snapshot<TState> State) where TState : notnull {
    internal LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;
    internal Option<View> Face { get; init; }
    internal Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    internal bool LivePreview { get; init; } = true;

    internal View Drawn(Row<TState> row) {
        View control = row switch {
            Field<TState, bool> flag => Flagged(flag),
            Field<TState> field => Form.Control(field, State),
            Command<TState> command => Action(command, CommandState.Resolve(command, State)),
            Display<TState> display => State.Targets.Head.Bind(target => display.View(target, None)).IfNone(View.Empty),
            Group<TState> group => Grouped(group, Toolbar<TState>.Shown(group.Children, State).Strict()),
        };
        return control with {
            Key = row.Key || control.Key,
            Accessibility = control.Accessibility.Combine(new() { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Hinted(row, row.Help) },
        };

        Toggle Flagged(Field<TState, bool> flag) {
            Bound<bool> bound = flag.Member.In(State);
            return new(bound with { Settable = bound.Settable && bound.Refused.IsNone }) {
                Kind = flag.Kind == Some(ControlKind.Momentary) ? ControlKind.Momentary : ControlKind.Button,
                Content = [Faced(flag, None)],
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(bound.Refused.Map(static error => error.Message)) },
                Accessibility = new() { Refused = bound.Refused },
            };
        }

        View Grouped(Group<TState> group, Seq<Row<TState>> members)
            => (group.Folded ? None : Lead(members)).Match(Some: lead => Held(group, lead.Command, members, Action(lead.Command, lead.State)), None: () => Opened(group, members));
    }

    internal View Action(Row<TState> row, CommandState<TState> resolved, Option<string> badge = default) {
        HashSet<StyleState> states = CommandAppearance.Emphasized(row);
        bool opens = resolved is CommandState<TState>.Offered || row is Group<TState>;
        AccessibilityProperties spoken = CommandAppearance.Spoken(row, opens ? AccessibilityRole.MenuButton : AccessibilityRole.Button, badge, resolved.Refusal);
        View face = Faced(row, badge, opens ? Some(CommandAppearance.Chevron(90f)) : None);
        View control = resolved switch {
            CommandState<TState>.Offered { Choices: var choices } => new View.Opening(face, () => Menu(choices)),
            CommandState<TState>.Executable or CommandState<TState>.Refused => new View.Layers(face),
        };
        return control with {
            Style = new(StyleRole.Button) { States = resolved.IsEnabled ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Interaction = resolved.Action.Map<Interaction>(static run => new Interaction.Press(_ => run)), Help = Hinted(row, spoken.Description) },
            Accessibility = spoken,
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
            Accessibility = new() { Label = group.Name || lead.Name, Help = group.Help || lead.Help, Shortcut = group.Keys || lead.Keys },
        };

    internal View Opened(Group<TState> group, Seq<Row<TState>> members, Option<string> badge = default)
        => Action(group, members.IsEmpty ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, group.Key)) : new CommandState<TState>.Offered(members), badge);

    internal Menu<TState> Menu(Seq<Row<TState>> rows) => new(rows, State) { Badges = Badges, LivePreview = LivePreview };

    // --- [FACES]

    private View Faced(Row<TState> row, Option<string> badge, Option<View> disclosure = default) {
        View face = Shown(row).IfNone(() => CommandAppearance.Faced(CommandAppearance.Caption(row, static name => new View.Text(name) {
            Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half,
        }), Labels, disclosure));
        return badge.Map<View>(mark => new View.Layers(face, CommandAppearance.Overlay(mark))).IfNone(face);
    }

    private Option<View> Shown(Row<TState> row)
        => Face || RowAppearance.Of(row).Face.Bind(held => held is RowFace<TState> { Draw: var draw } ? State.Targets.Head.Map(draw) : None);

    private Option<View> Hinted(Row<TState> row, Option<string> help) {
        Option<string> name = row.Name.Filter(_ => Shown(row).IsSome || Labels == LabelPresentation.IconOnly || (Labels != LabelPresentation.Labeled && row.Icon.IsSome));
        return (from hidden in name
                from tip in CommandAppearance.HelpTip(help)
                select (View)new View.Flex(PhysicalAxis.Vertical, new View.Text(hidden) { Role = TypeRole.Label }, tip) { Gap = Gap.Row }) || CommandAppearance.HelpTip(help || name);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Buttons {
    extension<TState>(Row<TState> row) where TState : notnull {
        public View Button(Snapshot<TState> state, Option<LabelPresentation> labels = default, Option<View> face = default)
            => new CommandButton<TState>(state) { Labels = labels.IfNone(LabelPresentation.Adaptive), Face = face }.Drawn(row);
    }

    extension(Row<Unit> row) {
        public View Button(Option<LabelPresentation> labels = default, Option<View> face = default) => row.Button(CommandState.Stateless, labels, face);
    }

    public static View.Layers Pressable(Seq<View> face, Option<Interaction> part, AccessibilityProperties spoken, HashSet<StyleState> states = default, Option<StyleRole> role = default)
        => new(face) {
            Style = new(role || Some(StyleRole.Button)) { States = part.IsSome ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Interaction = part, Help = CommandAppearance.HelpTip(spoken.Description || spoken.Label.Filter(_ => !face.Exists(static view => view is View.Text))) },
            Accessibility = spoken.Combine(new() { Role = AccessibilityRole.Button }),
        };

    public static View.Layers Dismiss(Key key, string label, IO<Unit> remove)
        => Pressable([], Some<Interaction>(new Interaction.Press(_ => remove) { Delete = remove }), new AccessibilityProperties { Label = label }, role: StyleRole.Dismiss) with { Key = key };
}

internal static class CommandAppearance {
    internal static Seq<View> Caption<TState>(Row<TState> row, Func<string, View> label) where TState : notnull
        => row.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq() + row.Name.Map(label).ToSeq();

    internal static View Faced(Seq<View> parts, LabelPresentation labels, Option<View> disclosure = default) {
        return parts.Strict() is [var icon, _, ..] and var caption ? Shown(Line(caption), Line([icon])) : Line(parts);

        View Shown(View labeled, View compact) {
            View fitted = new View.Fitted(labeled, compact) { Along = PhysicalAxis.Horizontal };
            return labels.Map(adaptive: fitted, labeled: labeled, iconOnly: compact, synchronized: fitted);
        }

        View Line(Seq<View> views) => new View.Flex(PhysicalAxis.Horizontal, views + disclosure.ToSeq()) { Align = UnitPoint.Center };
    }

    internal static HashSet<StyleState> Emphasized(Emphasis emphasis)
        => emphasis.Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]);

    internal static HashSet<StyleState> Emphasized<TState>(Row<TState> row) where TState : notnull => row is Command<TState> command ? Emphasized(command.Emphasis) : [];

    internal static AccessibilityProperties Spoken<TState>(Row<TState> row, AccessibilityRole role, Option<string> badge, Option<Error> refusal) where TState : notnull
        => new() { Role = role, Label = AccessibilityProperties.Joined(Seq(row.Name, badge).Somes()), Help = row.Help, Refused = refusal, Shortcut = row.Keys };

    internal static Option<View> HelpTip(Option<string> text) => text.Map<View>(static help => new View.Text(help) { Role = TypeRole.Note });

    internal static View Badge(string text) => new View.Text(text) { Style = StyleRole.Badge, VerticalAlignment = Fraction.Half };

    internal static View Overlay(string text) => new View.Flex(PhysicalAxis.Horizontal, Badge(text)) { Align = UnitPoint.TopTrailing }.Grown();

    internal static View Chevron(Option<float> turn)
        => new View.Layers { Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = turn }).WithState(StyleState.Changed) };

    internal static Interaction.Choose Hover<TState>(Snapshot<TState> state, Seq<(Key Key, Option<IO<Unit>> Preview)> items, bool live) where TState : notnull {
        Seq<(Key Key, IO<Unit> Apply)> actions = live ? items.Choose(static item => item.Preview.Map(preview => (item.Key, preview))).Strict() : [];
        HashMap<Key, IO<Unit>> previews = toHashMap(actions);
        return new(actions.Map(static action => action.Key)) {
            Hovered = !previews.IsEmpty || CommandState.PreviewHeld(state)
                ? Some<Func<Option<Key>, IO<Unit>>>(key => key.Bind(previews.Find).IfNone(() => CommandState.CancelPreview(state))) : None,
        };
    }
}
