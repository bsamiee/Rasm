using System.Globalization;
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
using SuperLinq;

namespace Rasm.Skia.Controls.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Menu<TState>(Seq<Row<TState>> Rows, Snapshot<TState> State) : View.Component where TState : notnull {
    private static readonly Func<Key, Option<View>> s_noPreview = static _ => None;

    public Option<Bound<string>> Query { get; init; }
    public Seq<Key> Recent { get; init; }
    public Func<Key, Option<View>> Preview { get; init; } = s_noPreview;
    public Func<TState, Key, Option<string>> Badges { get; init; } = static (_, _) => None;
    public Option<View> EmptyContent { get; init; }
    public Messages Messages { get; init => field = value | Messages.Of(typeof(View).Assembly); } = Messages.Of(typeof(TState).Assembly) | Messages.Of(typeof(View).Assembly);
    public bool LivePreview { get; init; } = true;
    public Option<NodaTime.Duration> SubmenuDelay { get; init; } = NodaTime.Duration.Zero;

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Search found = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);
        Seq<(CommandEntry<TState> Entry, View Item, Option<IO<Unit>> Run, Option<IO<Unit>> Preview)> items = Matching(found, culture).Map(entry => {
            Option<string> badge = State.Targets.Head.Bind(target => Badges(target, entry.Identity));
            (View view, Option<IO<Unit>> run, Option<IO<Unit>> preview) = entry.Row switch {
                Command<TState> command => Commanded(command, badge),
                Group<TState> group => (Submenu(group, group.Children, badge), None, None),
                Field<TState, bool> flag => Toggled(flag, flag.Member.In(State), badge),
                Field<TState> field => (InlineField(entry.Key, field), None, None),
                Display<TState> display => (State.Targets.Head.Bind(target => display.View(target, None)).IfNone(Empty), None, None),
            };
            return (Entry: entry, Item: view.Stretched(PhysicalAxis.Horizontal) with { Key = entry.Key }, Run: run, Preview: preview);
        }).Strict();

        Interaction.Choose choose = CommandAppearance.Hover(State, items.Map(static item => (item.Entry.Key, item.Preview)), LivePreview);
        Seq<View> rows = toSeq(items.GroupAdjacent(static item => item.Entry.Section)).Map((section, index) => {
            Key first = section.First().Entry.Key;
            return (index is 0 ? Seq<View>() : Seq(Divider(PhysicalAxis.Vertical) with { Key = new Key.Named(nameof(StyleRole.Divider)).Under(first) }))
                + section.Key.Map<View>(name => new Text(name) {
                    Key = new Key.Named(nameof(StyleRole.Section)).Under(first),
                    Role = TypeRole.Note,
                    Accessibility = new() { Role = AccessibilityRole.Heading },
                }).ToSeq() + toSeq(section.Select(static item => item.Item));
        }).Flatten();
        View list = EmptyContent.Filter(_ => items.IsEmpty).IfNone(() =>
            new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, rows) {
                Gap = Gap.Row,
                Behavior = Behavior.None with { Interaction = choose },
            }).Grown());
        View body = ReferenceEquals(Preview, s_noPreview) ? list : Inspected();
        return new Flex(PhysicalAxis.Vertical, Query.Map<View>(query => new TextField(query) {
            Key = Slots.Search,
            Kind = ControlKind.Search,
            Clears = true,
            PreserveOnBlur = true,
            Submitted = Some<Func<string, IO<Unit>>>(text => Submitted(Search.Of(text)).IfNone(unitIO)),
        }).ToSeq().Add(body)) {
            Style = StyleRole.Menu,
            Accessibility = new() { Role = AccessibilityRole.Menu },
        };

        View Inspected() {
            Option<CommandEntry<TState>> active = items.Find(item => context.Hovered.Exists(path => path.Exists(item.Entry.Key.Equals)))
                .Map(static item => item.Entry)
                || State.Hovered.Bind(key => items.Find(item => item.Entry.Key == key || item.Entry.Identity == key).Map(static item => item.Entry))
                || items.Head.Map(static item => item.Entry);
            Flex plain = new(PhysicalAxis.Horizontal, list) { Key = Slots.Fragment };
            return active.Bind(entry => Preview(entry.Identity).Map<View>(pane => new Layers(pane) { Key = entry.Key, BoxSizing = pane.BoxSizing }))
                .Match<View>(Some: pane => new Fitted(plain with { Views = plain.Views.Add(pane) }, plain), None: () => new Fitted(plain));
        }

        Option<IO<Unit>> Submitted(Search search)
            => search.Terms == found.Terms
                ? items.Choose(static item => item.Run).Head
                : Matching(search, culture).Choose(entry => entry.Row switch {
                    Command<TState> command => CommandState.Resolve(command, State).Action,
                    Field<TState, bool> flag => Immediate(flag, flag.Member.In(State)),
                    Field<TState> or Group<TState> or Display<TState> => None,
                }).Head;

        (View, Option<IO<Unit>>, Option<IO<Unit>>) Commanded(Command<TState> command, Option<string> badge) {
            CommandState<TState> resolved = CommandState.Resolve(command, State);
            View face = resolved switch {
                CommandState<TState>.Offered { Choices: var rows } => Submenu(command, rows, badge),
                CommandState<TState>.Executable or CommandState<TState>.Refused => Action(command, AccessibilityRole.MenuItem,
                    CommandAppearance.Emphasized(command), resolved.Refusal, resolved.Action.Map<Interaction>(static run => new Interaction.Press(_ => run)), badge, [Label(command)], context),
            };
            return (face, resolved.Action, resolved.PreviewAction);
        }

        (View, Option<IO<Unit>>, Option<IO<Unit>>) Toggled(Field<TState, bool> field, Bound<bool> bound, Option<string> badge) {
            HashSet<StyleState> states = Toggle.Marked(bound.Value).Union(bound.States);
            Bound<bool> availability = bound with { Settable = bound.Settable && bound.Refused.IsNone };
            return (Action(field, AccessibilityRole.CheckBox, states, bound.Refused, Toggle.Flipped(availability, field.Kind.IfNone(ControlKind.Check)), badge,
                [new Layers { Style = new(StyleRole.Checkmark) { States = states } }, Label(field)], context), Immediate(field, bound), None);
        }

        View InlineField(Key key, Field<TState> field) {
            Key caption = key.Caption();
            View control = Form.Control(field, State);
            Seq<View> labeled = field.Name.IsSome || field.Icon.IsSome
                ? [Label(field) with { Key = caption }, control.LabelledBy(caption).Stretched(PhysicalAxis.Horizontal)]
                : [control.Stretched(PhysicalAxis.Horizontal)];
            return new Flex(PhysicalAxis.Horizontal, labeled) {
                Align = UnitPoint.Leading,
                Gap = Gap.Cell,
                Style = StyleRole.ListRow,
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(field.Help) },
            };
        }

        View Submenu(Row<TState> row, Seq<Row<TState>> children, Option<string> badge)
            => new Opening(Face(row, [Label(row)], badge, Some(CommandAppearance.Chevron(context.RightToLeft ? Some(180f) : None)), context),
                () => new Menu<TState>(children, State) {
                    Badges = Badges, EmptyContent = EmptyContent, Preview = Preview, LivePreview = LivePreview, SubmenuDelay = SubmenuDelay, Messages = Messages,
                }) {
                Trigger = new Trigger.Press { Delay = SubmenuDelay },
                Side = UnitPoint.TopTrailing,
                Style = new(StyleRole.ListRow) { States = CommandAppearance.Emphasized(row) },
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(row.Help) },
                Accessibility = CommandAppearance.Spoken(row, AccessibilityRole.MenuItem, badge, None),
            };

        View Label(Row<TState> row) => new Flex(PhysicalAxis.Horizontal,
            CommandAppearance.Caption(row, label => new Text(found.Marked(label, culture)) { Role = TypeRole.Body, MaxLines = 1 })) { Align = UnitPoint.Leading };
    }

    private Seq<CommandEntry<TState>> Matching(Search search, CultureInfo culture) {
        Seq<CommandEntry<TState>> rows = CommandEntry<TState>.Shown(Rows, State).Bind(Entry).Strict();
        return search.Terms.IsEmpty && !Recent.IsEmpty ? Prioritized() : rows;

        Seq<CommandEntry<TState>> Entry(CommandEntry<TState> entry)
            => entry.Row switch {
                Group<TState> group when !group.Folded || !search.Terms.IsEmpty => entry.Members(group, State).Bind(Entry),
                Group<TState> group => Toolbar<TState>.Shown(group.Children, State).IsEmpty ? [] : Seq(entry),
                Command<TState> or Field<TState> or Display<TState> when search.Terms.IsEmpty
                    || search.Matches(entry.Row.Name.ToSeq() + entry.Row.Help.ToSeq() + entry.Row.Terms + entry.Section.ToSeq(), culture)
                    => Seq(entry),
                Command<TState> command => CommandState.ChoicesFor(command, State)
                    .Map(choices => CommandEntry<TState>.Shown(choices, State, entry.Key, command.Name || entry.Section).Bind(Entry)).IfNone([]),
                Field<TState> or Display<TState> => [],
            };

        Seq<CommandEntry<TState>> Prioritized() {
            ILookup<Key, CommandEntry<TState>> byIdentity = rows.ToLookup(static row => row.Identity);
            Seq<Key> ordered = Recent.Distinct().Strict();
            HashSet<Key> recent = toHashSet(ordered);
            Option<string> title = Messages.Write(culture, nameof(Recent));
            return ordered.Bind(key => toSeq(byIdentity[key]).Map(item => item with { Section = title }))
                + rows.Filter(item => !recent.Contains(item.Identity));
        }
    }

    private static Option<IO<Unit>> Immediate(Field<TState, bool> flag, Bound<bool> bound)
        => bound.Settable && bound.Refused.IsNone && flag.Kind != Some(ControlKind.Momentary)
            ? Some(bound.Write(EditPhase.Commit, !bound.Value.IfNone(noneValue: false)))
            : None;

    private View Action(Row<TState> row, AccessibilityRole role, HashSet<StyleState> states, Option<Error> refusal, Option<Interaction> part, Option<string> badge,
        Seq<View> content, BuildContext context) {
        AccessibilityProperties spoken = CommandAppearance.Spoken(row, role, badge, refusal);
        return Face(row, content, badge, None, context) with {
            Style = new(StyleRole.ListRow) { States = part.IsSome ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with { Interaction = part, Help = CommandAppearance.HelpTip(spoken.Description) },
            Accessibility = spoken,
        };
    }

    private Flex Face(Row<TState> row, Seq<View> content, Option<string> badge, Option<View> disclosure, BuildContext context) {
        Seq<View> trailing = badge.Map(CommandAppearance.Badge).ToSeq()
            + row.Keys.Map<View>(keys => new Text(keys.Spell(context.Theme.Host.Modifiers, context.Format.Culture, Messages)) { Style = StyleRole.Keycap }).ToSeq()
            + disclosure.ToSeq();
        return new(PhysicalAxis.Horizontal, trailing.IsEmpty ? content : content.Add(Empty.Stretched(PhysicalAxis.Horizontal)) + trailing) {
            Align = UnitPoint.Leading,
        };
    }
}
