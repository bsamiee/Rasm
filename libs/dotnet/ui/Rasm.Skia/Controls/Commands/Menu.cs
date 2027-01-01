using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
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

    public override View Build(BuildContext context) => Build(context, CommandEntry<TState>.Shown(Rows, State, context));

    internal Adaptive Opened(Seq<CommandEntry<TState>> entries) => new(context => Build(context, entries));

    private Flex Build(BuildContext context, Seq<CommandEntry<TState>> visible) {
        CultureInfo culture = context.Format.Culture;
        Search found = Search.Everything.With(Query);
        Seq<(CommandEntry<TState> Entry, Option<Interaction> Press, Option<IO<Unit>> Preview, View Item)> items = Matching(visible, found, context).Map(entry => {
            (Option<Interaction> press, Option<CommandState<TState>> command, Option<Bound<bool>> toggle) = Resolved(entry.Row);
            View item = Drawn(entry, press, command, toggle).Stretched(PhysicalAxis.Horizontal) with { Key = entry.Key };
            return (Entry: entry, Press: press, Preview: command.Bind(static held => held.PreviewAction), Item: item);
        }).Strict();

        Option<Interaction> hover = CommandAppearance.Hover(State, items.Map(static item => (item.Entry.Key, item.Preview)), LivePreview);
        Seq<View> rows = toSeq(items.GroupAdjacent(static item => (item.Entry.Scope, item.Entry.Section))).Map((section, index) => {
            Key first = section.First().Entry.Key;
            return (index is 0 ? Seq<View>() : Seq(Divider(PhysicalAxis.Vertical) with { Key = new Key.Named(nameof(StyleRole.Divider)).Under(first) }))
                + section.Key.Section.Map<View>(name => new Text(name) {
                    Key = new Key.Named(nameof(StyleRole.Section)).Under(first),
                    Role = TypeRole.Note,
                    Accessibility = new() { Role = AccessibilityRole.Heading },
                }).ToSeq() + toSeq(section.Select(static item => item.Item));
        }).Flatten();
        AccessibilityProperties scroll = new() { Label = (Accessibility.Label || Query.Map(static query => query.Name)).IfNone(nameof(Menu<>)) };
        View list = EmptyContent.Filter(_ => items.IsEmpty).IfNone(() =>
            new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, rows) {
                Gap = Gap.Row,
                Behavior = Behavior.None with { Interaction = hover },
            }) { Accessibility = scroll }.Grown());
        View body = ReferenceEquals(Preview, s_noPreview) ? list : Inspected();
        return new Flex(PhysicalAxis.Vertical, Query.Field.Map<View>(entry => entry with {
            Key = Slots.Search,
            Submitted = Some<Func<string, IO<Unit>>>(text => Submitted(Search.Of(text)).IfNone(unitIO)),
        }).ToSeq().Add(body)) {
            Style = StyleRole.Menu,
            Accessibility = scroll with { Role = AccessibilityRole.Menu },
        };

        View Inspected() {
            Seq<CommandEntry<TState>> entries = items.Map(static item => item.Entry);
            Option<CommandEntry<TState>> active = context.Hovered.Bind(path => entries.Find(entry => path.Exists(entry.Key.Equals)))
                || State.Hovered.Bind(key => entries.Find(item => item.Key == key || item.Identity == key)) || entries.Head;
            Flex plain = new(PhysicalAxis.Horizontal, list) { Key = Slots.Fragment };
            return active.Bind(entry => Preview(entry.Identity).Map<View>(pane => new Layers(pane) { Key = entry.Key, BoxSizing = pane.BoxSizing }))
                .Match<View>(Some: pane => new Fitted(plain with { Views = plain.Views.Add(pane) }, plain), None: () => new Fitted(plain));
        }

        Option<IO<Unit>> Submitted(Search search)
            => (search.Terms == found.Terms ? items.Choose(static item => item.Press) : Matching(visible, search, context).Choose(entry => Resolved(entry.Row).Press))
                .Choose(static part => part is Interaction.Press { Held.IsNone: true } click ? Some(click.Run(default)) : None).Head;

        (Option<Interaction> Press, Option<CommandState<TState>> Command, Option<Bound<bool>> Toggle) Resolved(Row<TState> row) {
            Option<CommandState<TState>> command = row is Command<TState> action ? CommandState.Resolve(action, State) : None;
            Option<Bound<bool>> toggle = row is Field<TState, bool> flag ? flag.Member.In(State) : None;
            return (command.Bind(static held => held.Press) || toggle.Filter(static bound => bound.Refused.IsNone)
                .Bind(bound => Toggle.Flipped(bound, row.Kind.IfNone(ControlKind.Check))), command, toggle);
        }

        View Drawn(CommandEntry<TState> entry, Option<Interaction> press, Option<CommandState<TState>> command, Option<Bound<bool>> toggle) {
            Option<string> badge = State.Targets.Head.Bind(target => Badges(target, entry.Identity));
            return entry.Row switch {
                Command<TState> action => command.Map(held => held switch {
                    CommandState<TState>.Offered { Choices: var choices } => Submenu(action, () => Nested(choices), badge),
                    CommandState<TState>.Executable or CommandState<TState>.Refused => Action(action, AccessibilityRole.MenuItem,
                        CommandAppearance.Emphasized(action), held.Refusal, press, badge, [Label(action)], context),
                }).IfNone(Empty),
                Group<TState> group => Submenu(group, () => Nested(group.Rows).Opened(entry.Members.Map(static member => member with { Section = None })), badge),
                Field<TState, bool> flag => toggle.Map(bound => {
                    HashSet<StyleState> states = Toggle.Marked(bound.Value).Union(bound.States);
                    return Action(flag, AccessibilityRole.CheckBox, states, bound.Refused, press, badge,
                        [new Layers { Style = new(StyleRole.Checkmark) { States = states } }, Label(flag)], context);
                }).IfNone(Empty),
                Field<TState> field => InlineField(entry.Key, field),
                Display<TState> display => State.Targets.Head.Bind(target => display.View(target, None)).IfNone(Empty),
            };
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

        Menu<TState> Nested(Seq<Row<TState>> children)
            => new(children, State) {
                Badges = Badges, EmptyContent = EmptyContent, Preview = Preview, LivePreview = LivePreview, SubmenuDelay = SubmenuDelay, Messages = Messages,
            };

        View Submenu(Row<TState> row, Func<View> children, Option<string> badge)
            => new Opening(Face(row, [Label(row)], badge, Some(CommandAppearance.Chevron(UnitPoint.Trailing, [StyleState.Changed])), context), children) {
                Trigger = new Trigger.Press { Delay = SubmenuDelay },
                Side = UnitPoint.TopTrailing,
                Style = new(StyleRole.ListRow) { States = CommandAppearance.Emphasized(row) },
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(row.Help) },
                Accessibility = CommandAppearance.Spoken(row, AccessibilityRole.MenuItem, badge, None),
            };

        View Label(Row<TState> row) => new Flex(PhysicalAxis.Horizontal,
            CommandAppearance.Caption(row, label => new Text(found.Marked(label, culture)) { Role = TypeRole.Body, MaxLines = 1 })) { Align = UnitPoint.Leading };
    }

    private Seq<CommandEntry<TState>> Matching(Seq<CommandEntry<TState>> visible, Search search, BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Seq<CommandEntry<TState>> rows = Entries(visible, search);
        return search.Terms.IsEmpty && !Recent.IsEmpty ? Prioritized() : rows;

        Seq<CommandEntry<TState>> Entries(Seq<CommandEntry<TState>> entries, Search remaining)
            => entries.Bind(entry => {
                Search missing = remaining.Terms.IsEmpty ? remaining : remaining.Unanswered(entry.Row, culture);
                return entry.Row switch {
                    Group<TState> group when !group.Folded || !search.Terms.IsEmpty => Entries(entry.Members, missing),
                    _ when missing.Terms.IsEmpty => Seq(entry),
                    Command<TState> command and not (Command<TState>.Run or Command<TState>.Change)
                        when CommandState.Resolve(command, State) is CommandState<TState>.Offered { Choices: var choices }
                        => Entries(CommandEntry<TState>.Shown(choices, State, context, entry.Key, command.Name || entry.Section), missing),
                    Group<TState> or Command<TState> or Field<TState> or Display<TState> => [],
                };
            });

        Seq<CommandEntry<TState>> Prioritized() {
            Seq<Key> ordered = Recent.Distinct().Strict();
            HashSet<Key> recent = toHashSet(ordered);
            ILookup<Option<Key>, CommandEntry<TState>> byIdentity = rows.ToLookup(row => recent.Contains(row.Key) ? Some(row.Key) : Some(row.Identity).Filter(recent.Contains));
            Option<string> title = Messages.Write(culture, nameof(Recent));
            return ordered.Bind(key => toSeq(byIdentity[key]).Map(item => item with { Scope = None, Section = title })) + toSeq(byIdentity[None]);
        }
    }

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
