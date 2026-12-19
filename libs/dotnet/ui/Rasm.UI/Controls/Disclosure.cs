using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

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
        Key toggleKey = new Key.Named("Toggle").Under(Open.Key);
        Key bodyKey = ContentKey.IfNone(() => new Key.Named("Content").Under(Open.Key));
        HashSet<StyleState> states = (open ? [StyleState.Chosen] : HashSet<StyleState>.Empty)
            .Union(Open.Settable ? [] : [StyleState.Disabled])
            .Union(Borderless ? [StyleState.Borderless] : []);
        View trigger = new Flex(PhysicalAxis.Horizontal,
            Seq<View>(new Layers { Style = new(StyleRole.Chevron) { States = open ? [StyleState.Chosen] : [] } })
            + Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(Title) {
                Role = TypeRole.Heading,
                MaxLines = 1,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            + Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Key = toggleKey,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Header) { States = states },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = Open.Settable ? Some<Part>(new Part.Press(_ => Open.Write(EditPhase.Commit, !open))) : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Title,
                Help = Note || Open.Help,
                Expanded = open,
                Relations = new AccessRelations { Controls = Some(bodyKey) },
            },
        };
        View header = Actions.IsEmpty
            ? trigger
            : new Flex(PhysicalAxis.Horizontal, Seq(trigger) + Actions) {
                Align = UnitPoint.Center,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        return new Flex(PhysicalAxis.Vertical, open
            ? Seq(header, new Layers(Content()) {
                Key = bodyKey,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Group,
                    LabelledBy = toggleKey,
                },
            })
            : Seq(header)) {
            Key = Open.Key,
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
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

    public override View Drawn(Context context) {
        HashSet<Key> opened = Open.Value.IfNone([]);
        int count = Sections.Count;
        return new Flex(PhysicalAxis.Vertical, Sections.Map((section, index) => {
            bool isOpen = opened.Contains(section.Key);
            bool canToggle = Open.Settable && !section.Disabled && !(Exclusive && !Collapsible && isOpen);
            Bound<bool> sectionOpen = new(section.Key.Under(Open.Key), section.Title, Some(isOpen), edit =>
                edit.From(Some(isOpen)).ToOption().Map(want => Open.Write(edit.Phase, NextOpen(opened, section.Key, want))).IfNone(unitIO)) {
                Settable = canToggle,
                Help = section.Note,
            };
            return (View)new Disclosure(section.Title, sectionOpen, section.Content) {
                Icon = section.Icon,
                Note = section.Note,
                Actions = section.Actions,
                Borderless = Borderless,
                Spoken = Accessible.Derived with {
                    Collection = new AccessCollection { PositionInSet = index + 1, SetSize = count, Selected = isOpen },
                },
            };
        })) {
            Key = Open.Key,
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Open.Name, Help = Open.Help },
        };
    }

    private HashSet<Key> NextOpen(HashSet<Key> current, Key section, bool want)
        => (Exclusive, want) switch {
            (true, true) => [section],
            (true, false) => Collapsible ? [] : current,
            (false, true) => current.TryAdd(section),
            (false, false) => current.Remove(section),
        };
}
