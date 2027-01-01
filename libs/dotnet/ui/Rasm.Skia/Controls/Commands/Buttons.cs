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

internal sealed record CommandButton<TState>(Row<TState> Row, Snapshot<TState> State, Seq<CommandEntry<TState>> Members, Func<TState, Key, Option<string>> Badges,
    Option<GroupPresentation> Grouping = default, Option<View> Face = default) where TState : notnull {
    internal LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;
    internal bool LivePreview { get; init; } = true;

    private Seq<Row<TState>> Choices { get; } = Members.Map(static entry => entry.Row);
    private Option<(Command<TState> Command, CommandState<TState> State)> Lead { get; } = Row switch {
        Command<TState> command => Some((command, CommandState.Resolve(command, State))),
        Group<TState> group when Grouping.Map(held => held.Map(inline: group.Name.IsNone, separated: false, dropdown: false, split: true)).IfNone(!group.Folded)
            => from command in Members.Choose(static entry => entry.Row is Command<TState> action ? Some(action) : None).Head
               let resolved = CommandState.Resolve(command, State)
               where resolved is CommandState<TState>.Executable
               select (command, resolved),
        Group<TState> or Field<TState> or Display<TState> => None,
    };

    internal Option<IO<Unit>> Preview => Lead.Bind(static lead => lead.State.PreviewAction);
    private Option<string> Badge { get; } = Row.Key.Bind(key => State.Targets.Head.Bind(target => Badges(target, key)));
    private Option<View> Shown { get; } = Face || Projected(Row, State);

    internal View Drawn() {
        View control = Row switch {
            Field<TState, bool> flag => Badged(Flagged(flag)),
            Field<TState> field => Badged(Form.Control(field, State)),
            Display<TState> display => Badged(State.Targets.Head.Bind(target => display.View(target, None)).IfNone(View.Empty)),
            Command<TState> or Group<TState> => Lead.Match(
                Some: lead => Row is Group<TState> group ? Held(group, lead.Command, Action(lead.Command, lead.State)) : Action(lead.Command, lead.State),
                None: () => Action(Row, Choices.IsEmpty ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, Row.Key)) : new CommandState<TState>.Offered(Choices))),
        };
        return control with {
            Key = Row.Key || control.Key,
            Accessibility = control.Accessibility.Combine(new() { Label = Row.Name, Help = Row.Help, Shortcut = Row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Hinted(Row, Shown, Row.Help) },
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
            Content = [Faced(flag, Shown, None)],
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(bound.Refused.Map(static error => error.Message)) },
            Accessibility = new() { Refused = bound.Refused },
        };
    }

    private View Action(Row<TState> row, CommandState<TState> resolved) {
        HashSet<StyleState> states = CommandAppearance.Emphasized(row);
        bool opens = resolved is CommandState<TState>.Offered || row is Group<TState>;
        AccessibilityProperties spoken = CommandAppearance.Spoken(row, opens ? AccessibilityRole.MenuButton : AccessibilityRole.Button, Badge, resolved.Refusal);
        Option<View> shown = ReferenceEquals(row, Row) ? Shown : Face || Projected(row, State);
        View face = Faced(row, shown, Badge, opens ? Some(CommandAppearance.Chevron(UnitPoint.Bottom, [StyleState.Changed])) : None);
        View control = resolved is CommandState<TState>.Offered { Choices: var choices } ? new View.Opening(face, () => Menu(choices)) : new View.Layers(face);
        return control with {
            Style = new(StyleRole.Button) { States = resolved.IsEnabled ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Interaction = resolved.Press, Help = Hinted(row, shown, spoken.Description) },
            Accessibility = spoken,
        };
    }

    private View.Opening Held(Group<TState> group, Command<TState> lead, View leading)
        => new(Grouping != Some(GroupPresentation.Split) ? leading
            : new View.Flex(PhysicalAxis.Horizontal, leading, new View.Opening(CommandAppearance.Chevron(UnitPoint.Bottom, [StyleState.Changed]), () => Menu(Choices)) {
                Key = Slots.Overflow,
                Style = StyleRole.Button,
                Accessibility = CommandAppearance.Spoken(group with { Name = group.Name || lead.Name }, AccessibilityRole.MenuButton, None, None),
            }) { Align = UnitPoint.Center }, () => Menu(Choices)) {
            Trigger = new Trigger.Held(),
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(group.Help || lead.Help) },
            Accessibility = new() { Label = group.Name || lead.Name, Help = group.Help || lead.Help, Shortcut = group.Keys || lead.Keys },
        };

    private View Menu(Seq<Row<TState>> rows) {
        Menu<TState> menu = new(rows, State) { Badges = Badges, LivePreview = LivePreview };
        return Row is Group<TState> && Grouping.IsSome ? menu.Opened(Members.Map(static member => member with { Section = None })) : menu;
    }

    private View Faced(Row<TState> row, Option<View> shown, Option<string> badge, Option<View> disclosure = default) {
        View face = shown.IfNone(() => CommandAppearance.Faced(CommandAppearance.Caption(row, static name => new View.Text(name) {
            Role = TypeRole.Label, MaxLines = 1, VerticalAlignment = Fraction.Half,
        }), Labels, disclosure));
        return badge.Map<View>(mark => new View.Layers(face, CommandAppearance.Overlay(mark))).IfNone(face);
    }

    private static Option<View> Projected(Row<TState> row, Snapshot<TState> state)
        => DrawnAppearance.Of(row.Appearance).Face.Bind(held => held is StateProjection<TState, View> { Read: var draw } ? state.Targets.Head.Bind(draw) : None);

    private Option<View> Hinted(Row<TState> row, Option<View> shown, Option<string> help) {
        Option<string> name = row.Name.Filter(_ => shown.IsSome || Labels == LabelPresentation.IconOnly || (Labels != LabelPresentation.Labeled && (row.Icon.IsSome || row.Picture.IsSome)));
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
            => new CommandButton<TState>(row, state, row is Group<TState> ? CommandEntry<TState>.Shown(row.Children, state, scope: row.Key) : [],
                static (_, _) => None, Face: face) { Labels = labels.IfNone(LabelPresentation.Adaptive) }.Drawn();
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

    public static View Disclosure(Option<bool> open, Option<IO<Unit>> toggle = default, Option<Key> owner = default, Option<string> label = default)
        => open.Map(shown => CommandAppearance.Chevron(UnitPoint.Trailing, CommandAppearance.Marks(shown, toggle.IsSome)) with {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Accessibility = new() { Role = AccessibilityRole.Disclosure, Label = label, Expanded = shown },
            Behavior = Behavior.None with { Interaction = toggle.Map<Interaction>(static run => new Interaction.Press(_ => run)) },
        }).IfNone(s_spacer);

    public static View.Layers Dismiss(Key key, string label, IO<Unit> remove)
        => Pressable([], Some<Interaction>(new Interaction.Press(_ => remove) { Delete = remove }), new AccessibilityProperties { Label = label }, role: StyleRole.Dismiss) with { Key = key };
}

internal static class CommandAppearance {
    private static readonly BoxSizing s_icon = new(new Sizing.Fixed(new StyleLength { Icons = 1f }), new Sizing.Fixed(new StyleLength { Icons = 1f }));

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

    internal static HashSet<StyleState> Marks(bool chosen, bool enabled)
        => [.. chosen ? Seq(StyleState.Chosen) : [], .. enabled ? [] : Seq(StyleState.Disabled)];

    internal static View Badge(string text) => new View.Text(text) { Style = StyleRole.Badge, VerticalAlignment = Fraction.Half };
    internal static View Overlay(string text) => new View.Flex(PhysicalAxis.Horizontal, Badge(text)) { Align = UnitPoint.TopTrailing }.Grown();

    internal static View Chevron(UnitPoint toward, HashSet<StyleState> states = default) {
        Vector2 reach = toward.Vector - UnitPoint.Center.Vector;
        return new View.Layers {
            Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = float.RadiansToDegrees(float.Atan2(reach.Y, reach.X)) }) with { States = states },
        };
    }

    internal static Option<Interaction> Hover<TState>(Snapshot<TState> state, Seq<(Key Key, Option<IO<Unit>> Preview)> items, bool live) where TState : notnull {
        Seq<(Key Key, IO<Unit> Apply)> actions = live ? items.Choose(static item => item.Preview.Map(preview => (item.Key, preview))).Strict() : [];
        HashMap<Key, IO<Unit>> previews = toHashMap(actions);
        return previews.IsEmpty && !CommandState.PreviewHeld(state) ? None : Some<Interaction>(new Interaction.Choose(actions.Map(static action => action.Key)) {
            Hovered = Some<Func<Option<Key>, IO<Unit>>>(key => key.Bind(previews.Find).IfNone(() => CommandState.CancelPreview(state))),
        });
    }
}
