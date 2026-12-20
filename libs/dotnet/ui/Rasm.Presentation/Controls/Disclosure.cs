using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Disclosure(string Title, Bound<bool> Open, Func<View> Content) : View.Component {
    public Disclosure(string title, Bound<bool> open, View content) : this(title, open, () => content) { }

    public Option<Icon> Icon { get; init; }
    public Option<string> Note { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Borderless { get; init; }
    public Option<Key> ContentKey { get; init; }

    public override View Drawn(Context context) {
        bool open = Open.Value.IfNone(noneValue: false);
        Key toggleKey = new Key.Named(nameof(Toggle)).Under(Open.Key);
        Key bodyKey = ContentKey.IfNone(() => new Key.Named(nameof(Content)).Under(Open.Key));
        BoxSizing width = BoxSizing.Content with { Width = Sizing.Fill };
        View trigger = new Flex(PhysicalAxis.Horizontal,
            Seq<View>(new Layers { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } })
            + Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(Title) { Role = TypeRole.Heading, MaxLines = 1, BoxSizing = width })
            + Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Key = toggleKey,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Header) { States = DisclosureState.Marks(open, Open.Settable).Union(Borderless ? [StyleState.Borderless] : []) },
            BoxSizing = width,
            Behavior = Behavior.None with {
                Part = Open.Settable ? Some<Part>(new Part.Press(_ => Open.Edited(new Edit<bool>(EditPhase.Commit, static current => !current) { Value = open }))) : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Title,
                Help = Note || Open.Help,
                Expanded = open,
                Relations = new AccessRelations { Controls = bodyKey },
            },
        };
        View header = Actions.IsEmpty ? trigger : new Flex(PhysicalAxis.Horizontal, trigger.Cons(Actions)) { Align = UnitPoint.Center, BoxSizing = width };
        return new Flex(PhysicalAxis.Vertical, open
            ? Seq(header, new Layers(Content()) {
                Key = bodyKey,
                BoxSizing = width,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = toggleKey },
            })
            : Seq(header)) {
            Key = Open.Key,
            Gap = Gap.Row,
            BoxSizing = width,
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Title },
        };
    }
}

public sealed record AccordionSection(Key Key, string Title, Func<View> Content) {
    public AccordionSection(Key key, string title, View content) : this(key, title, () => content) { }

    public Option<Icon> Icon { get; init; }
    public Option<string> Note { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Disabled { get; init; }
}

public sealed record Accordion(Seq<AccordionSection> Sections, Bound<HashSet<Key>> Open) : View.Component {
    public bool Exclusive { get; init; }
    public bool Collapsible { get; init; } = true;
    public bool Borderless { get; init; }

    public override View Drawn(Context context)
        => new Flex(PhysicalAxis.Vertical, Sections.Map((section, index) => {
            bool isOpen = Open.Value.Exists(opened => opened.Contains(section.Key));
            Bound<bool> sectionOpen = Open.Focused<bool>(opened => opened.Contains(section.Key),
                (opened, want) => (Exclusive, want) switch {
                    (true, true) => HashSet(section.Key),
                    (true, false) => Collapsible ? HashSet<Key>() : opened,
                    (false, true) => opened.TryAdd(section.Key),
                    (false, false) => opened.Remove(section.Key),
                }) with {
                Key = section.Key.Under(Open.Key),
                Name = section.Title,
                Value = isOpen,
                Settable = Open.Settable && !section.Disabled && !(Exclusive && !Collapsible && isOpen),
                Help = section.Note,
            };
            return (View)new Disclosure(section.Title, sectionOpen, section.Content) {
                Icon = section.Icon,
                Note = section.Note,
                Actions = section.Actions,
                Borderless = Borderless,
                Spoken = Accessible.Derived with {
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Sections.Count, Selected = isOpen },
                },
            };
        })) {
            Key = Open.Key,
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Open.Name, Help = Open.Help },
        };
}
