using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A row as a button. What it runs and previews is settled once, and copies with other labels keep it")]
internal sealed record CommandButton<TState>(Row<TState> Row, Snapshot<TState> State, Option<GroupPresentation> Grouping = default) where TState : notnull {
    private (Option<(Command<TState> Command, CommandState<TState> State)> Lead, Seq<Row<TState>> Members) Resolved { get; } = Resolve(Row, State, Grouping);

    internal LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;
    internal Option<View> Face { get; init; }
    internal Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    internal bool LivePreview { get; init; } = true;

    internal Option<IO<Unit>> Preview => Resolved.Lead.Bind(static lead => lead.State.PreviewAction);

    private Option<string> Badge => from key in Row.Key from target in State.Targets.Head from mark in Badges(target, key) select mark;

    private static (Option<(Command<TState>, CommandState<TState>)>, Seq<Row<TState>>) Resolve(Row<TState> row, Snapshot<TState> state, Option<GroupPresentation> grouping) {
        return row switch {
            Command<TState> command => (Some((command, CommandState.Resolve(command, state))), []),
            Group<TState> group => Grouped(group, CommandEntry<TState>.Shown(group.Children, state, group.Key, group.Name).Map(static entry => entry.Row).Strict()),
            Field<TState> or Display<TState> => (None, []),
        };

        (Option<(Command<TState>, CommandState<TState>)>, Seq<Row<TState>>) Grouped(Group<TState> owner, Seq<Row<TState>> members)
            => (from command in toSeq(members.OfType<Command<TState>>()).Head
                where grouping.Map(held => held.Map(inline: owner.Name.IsNone, separated: false, dropdown: false, split: true)).IfNone(!owner.Folded)
                let resolved = CommandState.Resolve(command, state)
                where resolved is CommandState<TState>.Executable
                select (command, resolved), members);
    }

    internal View Drawn() {
        View control = Row switch {
            Field<TState, bool> flag => Badged(Flagged(flag)),
            Field<TState> field => Badged(Form.Control(field, State)),
            Display<TState> display => Badged(State.Targets.Head.Bind(target => display.View(target, None)).IfNone(View.Empty)),
            Command<TState> or Group<TState> => Resolved.Lead.Match(
                Some: lead => Row is Group<TState> group ? Held(group, lead.Command, Action(lead.Command, lead.State)) : Action(Row, lead.State),
                None: () => Action(Row, Resolved.Members.IsEmpty ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, Row.Key)) : new CommandState<TState>.Offered(Resolved.Members))),
        };
        return control with {
            Key = Row.Key || control.Key,
            Accessibility = control.Accessibility.Combine(new() { Label = Row.Name, Help = Row.Help, Shortcut = Row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Hinted(Row, Row.Help) },
        };

        View Badged(View held) => Badge.Map<View>(mark => new View.Layers(held with {
            Key = None,
            Accessibility = held.Accessibility with { Label = AccessibilityProperties.Joined(Seq(held.Accessibility.Label || Row.Name, Some(mark)).Somes()) },
        }, CommandAppearance.Overlay(mark)) { BoxSizing = held.BoxSizing }).IfNone(held);
    }

    private Toggle Flagged(Field<TState, bool> flag) {
        Bound<bool> bound = flag.Member.In(State);
        return new(bound with { Settable = bound.Settable && bound.Refused.IsNone }) {
            Kind = flag.Kind == Some(ControlKind.Momentary) ? ControlKind.Momentary : ControlKind.Button,
            Content = [Faced(flag, None)],
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(bound.Refused.Map(static error => error.Message)) },
            Accessibility = new() { Refused = bound.Refused },
        };
    }

    private View Action(Row<TState> row, CommandState<TState> resolved) {
        HashSet<StyleState> states = CommandAppearance.Emphasized(row);
        bool opens = resolved is CommandState<TState>.Offered || row is Group<TState>;
        AccessibilityProperties spoken = CommandAppearance.Spoken(row, opens ? AccessibilityRole.MenuButton : AccessibilityRole.Button, Badge, resolved.Refusal);
        View face = Faced(row, Badge, opens ? Some(CommandAppearance.Chevron(UnitPoint.Bottom, [StyleState.Changed])) : None);
        View control = resolved is CommandState<TState>.Offered { Choices: var choices } ? new View.Opening(face, () => Menu(choices)) : new View.Layers(face);
        return control with {
            Style = new(StyleRole.Button) { States = resolved.IsEnabled ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Interaction = resolved.Action.Map<Interaction>(static run => new Interaction.Press(_ => run)), Help = Hinted(row, spoken.Description) },
            Accessibility = spoken,
        };
    }

    private View.Opening Held(Group<TState> group, Command<TState> lead, View leading)
        => new View.Opening(Grouping != Some(GroupPresentation.Split) ? leading
            : new View.Flex(PhysicalAxis.Horizontal, leading, new View.Opening(CommandAppearance.Chevron(UnitPoint.Bottom, [StyleState.Changed]), () => Menu(Resolved.Members)) {
                Key = Slots.Overflow,
                Style = StyleRole.Button,
                Accessibility = CommandAppearance.Spoken(group with { Name = group.Name || lead.Name }, AccessibilityRole.MenuButton, None, None),
            }) { Align = UnitPoint.Center }, () => Menu(Resolved.Members)) {
            Trigger = new Trigger.Held(),
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(group.Help || lead.Help) },
            Accessibility = new() { Label = group.Name || lead.Name, Help = group.Help || lead.Help, Shortcut = group.Keys || lead.Keys },
        };

    private Menu<TState> Menu(Seq<Row<TState>> rows) => new(rows, State) { Badges = Badges, LivePreview = LivePreview };

    // --- [FACES]

    private View Faced(Row<TState> row, Option<string> badge, Option<View> disclosure = default) {
        View face = Shown(row).IfNone(() => CommandAppearance.Faced(CommandAppearance.Caption(row, static name => new View.Text(name) {
            Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half,
        }), Labels, disclosure));
        return badge.Map<View>(mark => new View.Layers(face, CommandAppearance.Overlay(mark))).IfNone(face);
    }

    private Option<View> Shown(Row<TState> row)
        => Face || DrawnAppearance.Of(row.Appearance).Face.Bind(held => held is StateProjection<TState, View> { Read: var draw } ? State.Targets.Head.Bind(draw) : None);

    private Option<View> Hinted(Row<TState> row, Option<string> help) {
        Option<string> name = row.Name.Filter(_ => Shown(row).IsSome || Labels == LabelPresentation.IconOnly || (Labels != LabelPresentation.Labeled && (row.Icon.IsSome || row.Picture.IsSome)));
        return (from hidden in name
                from tip in CommandAppearance.HelpTip(help)
                select (View)new View.Flex(PhysicalAxis.Vertical, new View.Text(hidden) { Role = TypeRole.Label }, tip) { Gap = Gap.Row }) || CommandAppearance.HelpTip(help || name);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Buttons {
    private static readonly View s_spacer = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    extension<TState>(Row<TState> row) where TState : notnull {
        public View Button(Snapshot<TState> state, Option<LabelPresentation> labels = default, Option<View> face = default)
            => new CommandButton<TState>(row, state) { Labels = labels.IfNone(LabelPresentation.Adaptive), Face = face }.Drawn();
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

    [Description("The chevron that folds and unfolds what an owner holds. Without anything to fold it keeps the room of one, so that rows stay in line")]
    public static View Disclosure(Option<bool> open, Option<IO<Unit>> toggle = default, Option<Key> owner = default, Option<string> label = default)
        => open.Map(shown => CommandAppearance.Chevron(UnitPoint.Trailing, CommandAppearance.Folds(shown, toggle.IsSome)) with {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Accessibility = new() { Role = AccessibilityRole.Disclosure, Label = label, Expanded = shown },
            Behavior = Behavior.None with { Interaction = toggle.Map<Interaction>(static run => new Interaction.Press(_ => run)) },
        }).IfNone(s_spacer);

    public static View.Layers Dismiss(Key key, string label, IO<Unit> remove)
        => Pressable([], Some<Interaction>(new Interaction.Press(_ => remove) { Delete = remove }), new AccessibilityProperties { Label = label }, role: StyleRole.Dismiss) with { Key = key };
}

internal static class CommandAppearance {
    private static readonly BoxSizing s_icon = new(new Sizing.Fixed(new StyleLength { Icons = 1f }), new Sizing.Fixed(new StyleLength { Icons = 1f }));

    [Description("The icon of a row, else its picture at the size of one, and then its name")]
    internal static Seq<View> Caption<TState>(Row<TState> row, Func<string, View> label) where TState : notnull
        => (row.Icon.Map<View>(static icon => new View.Glyph(icon)) || row.Picture.Map(static picture => LivePicture.Pictured(picture) with { BoxSizing = s_icon })).ToSeq()
            + row.Name.Map(label).ToSeq();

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

    [Description("How a chevron and its header show that what they fold is open, and that nobody may change it")]
    internal static HashSet<StyleState> Folds(bool open, bool enabled)
        => HashSet<StyleState>().Union(open ? [StyleState.Chosen] : []).Union(enabled ? [] : [StyleState.Disabled]);

    internal static View Badge(string text) => new View.Text(text) { Style = StyleRole.Badge, VerticalAlignment = Fraction.Half };

    internal static View Overlay(string text) => new View.Flex(PhysicalAxis.Horizontal, Badge(text)) { Align = UnitPoint.TopTrailing }.Grown();

    [Description("An arrow head toward an edge as its reader takes it, so that trailing is left from right to left. Changed, it shows where a row hides its own until a person reaches for them")]
    internal static View Chevron(UnitPoint toward, HashSet<StyleState> states = default) {
        Vector2 reach = toward.Vector - UnitPoint.Center.Vector;
        return new View.Layers {
            Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = float.RadiansToDegrees(float.Atan2(reach.Y, reach.X)) }) with { States = states },
        };
    }

    internal static Interaction.Choose Hover<TState>(Snapshot<TState> state, Seq<(Key Key, Option<IO<Unit>> Preview)> items, bool live) where TState : notnull {
        Seq<(Key Key, IO<Unit> Apply)> actions = live ? items.Choose(static item => item.Preview.Map(preview => (item.Key, preview))).Strict() : [];
        HashMap<Key, IO<Unit>> previews = toHashMap(actions);
        return new(actions.Map(static action => action.Key)) {
            Hovered = !previews.IsEmpty || CommandState.PreviewHeld(state)
                ? Some<Func<Option<Key>, IO<Unit>>>(key => key.Bind(previews.Find).IfNone(() => CommandState.CancelPreview(state))) : None,
        };
    }
}
