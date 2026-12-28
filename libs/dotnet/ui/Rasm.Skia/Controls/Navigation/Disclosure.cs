using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DisclosureState {
    public static readonly DisclosureState Leaf = new(None);
    public static readonly DisclosureState Closed = new(expanded: false);
    public static readonly DisclosureState Open = new(expanded: true);

    internal Option<bool> Expanded { get; }

    public static View Spacer { get; } = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    public static DisclosureState Of(bool open) => open ? Open : Closed;

    internal static HashSet<StyleState> Marks(bool expanded, bool enabled)
        => HashSet<StyleState>().Union(expanded ? [StyleState.Chosen] : []).Union(enabled ? [] : [StyleState.Disabled]);

    public View Drawn(Option<IO<Unit>> toggle, Option<Key> owner = default, Option<string> label = default)
        => Expanded.Map(shown => (View)new View.Layers {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Style = new(StyleRole.Chevron) { States = Marks(shown, toggle.IsSome) },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Label = label, Expanded = shown },
            Behavior = Behavior.None with { Interaction = toggle.Map(static run => (Interaction)new Interaction.Press(_ => run)) },
        }).IfNone(Spacer);
}

public sealed record Disclosure(Heading Header, Func<View> Content) : View.Component {
    public Disclosure(string title, Bound<bool> open, Func<View> content) : this(new Heading(title), content) => Open = open;

    public Option<Bound<bool>> Open { get; init; }
    public ElementStyle HeaderStyle { get; init; } = ElementStyle.None;
    public bool ChevronFirst { get; init; }
    public bool Divided { get; init; }
    public Gap Gap { get; init; } = Gap.Row;

    public override View Build(BuildContext context) {
        bool open = Open.ForAll(static bound => bound.Value.IfNone(noneValue: false));
        Key key = (Key || Open.Map(static bound => bound.Key) || Header.Key || Header.Title.Map(static Key (name) => new Key.Named(name))).IfNone(View.Handle);
        Key toggleKey = new Key.Named(nameof(Open)).Under(key);
        Key bodyKey = new Key.Named(nameof(Content)).Under(key);
        bool titled = Header.Title.IsSome || Header.Summary.IsSome || Header.Icon.IsSome;
        Heading heading = Open.Match(
            Some: bound => titled
                ? Header with { Titled = face => Trigger(bound, [face.Stretched(PhysicalAxis.Horizontal)]) }
                : Header with { Actions = Header.Actions.Add(Trigger(bound, [])) },
            None: () => Header with { Style = Header.Style.Combine(HeaderStyle) });
        return new Flex(PhysicalAxis.Vertical, [
            .. Divided ? Seq(Divider(PhysicalAxis.Vertical)) : [],
            .. titled || !heading.Actions.IsEmpty ? Seq<View>(heading) : [],
            .. open ? Seq(Open.Match<View>(
                Some: _ => new Layers(Content()) {
                    Key = bodyKey,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = toggleKey },
                }.Stretched(PhysicalAxis.Horizontal),
                None: Content)) : [],
        ]) {
            Key = Key.IsNone ? Some(key) : None,
            Gap = Gap,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Spoken.Combine(Accessible.Derived with { Role = AccessRole.Group, Label = Header.Title, Help = Header.Help, Expanded = Open.Map(_ => open) }),
        };

        View Trigger(Bound<bool> bound, Seq<View> face) {
            HashSet<StyleState> marks = DisclosureState.Marks(open, bound.Settable).Union(HeaderStyle.States);
            View chevron = new Layers { Style = new(StyleRole.Chevron) { States = marks } };
            Accessible spoken = (Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Header.Title,
                Help = Header.Help || Header.Summary,
                Expanded = open,
                Relations = open ? Some(new AccessRelations { Controls = bodyKey }) : None,
            }).Describing(bound);
            return new Flex(PhysicalAxis.Horizontal, ChevronFirst ? chevron.Cons(face) : face.Add(chevron)) {
                Key = toggleKey,
                Align = UnitPoint.Center,
                Style = HeaderStyle.Role.IsSome ? HeaderStyle with { States = marks.Union(bound.States) } : HeaderStyle,
                Behavior = Behavior.None with {
                    Interaction = bound.Settable ? Some<Interaction>(new Interaction.Press(_ => bound.Write(EditPhase.Commit, !open))) : None,
                    Help = CommandAppearance.HelpTip(spoken.Help),
                },
                Spoken = spoken,
            };
        }
    }
}

public sealed record Accordion(Seq<Destination> Destinations, Bound<HashSet<Key>> Open) : View.Component {
    public bool Exclusive { get; init; }
    public bool Collapsible { get; init; } = true;
    public ElementStyle HeaderStyle { get; init; } = StyleRole.Header;

    public override View Build(BuildContext context) {
        Seq<Destination> sections = toSeq(Destinations.DistinctBy(static section => section.Key)).Strict();
        Bound<HashSet<Key>> opened = Open with { Value = Open.Value.IfNone([]) };
        return new Flex(PhysicalAxis.Vertical, sections.Map((section, index) => {
            Item<Key> face = section.Face.In(context.Format.Culture);
            bool isOpen = opened.Value.Exists(keys => keys.Contains(section.Key));
            return (View)new Disclosure(new Heading(face.Name) {
                Icon = face.Icon,
                Summary = face.Note,
                Along = PhysicalAxis.Horizontal,
                Role = TypeRole.Heading,
                Actions = section.Actions,
            }, section.Content.IfNone(static () => static () => Empty)) {
                Open = opened.Focused<bool>(keys => keys.Contains(section.Key),
                    (keys, want) => (Exclusive, want) switch {
                        (true, true) => HashSet(section.Key),
                        (false, true) => keys.TryAdd(section.Key),
                        (_, false) => Collapsible ? keys.Remove(section.Key) : keys,
                    }) with {
                    Key = section.Key.Under(Open.Key),
                    Name = face.Name,
                    Settable = Open.Settable && section.Enabled && (Collapsible || !isOpen),
                    Help = face.Note,
                },
                HeaderStyle = HeaderStyle,
                ChevronFirst = true,
                Spoken = Accessible.Derived with {
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = sections.Count, Selected = isOpen },
                },
            };
        })) {
            Key = Open.Key,
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Open.Name, Help = Open.Help },
        };
    }
}
