using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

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
        HashSet<StyleState> marks = DisclosureState.Marks(open, Open.Settable);
        View trigger = new Flex(PhysicalAxis.Horizontal,
            Seq<View>(new Layers { Style = new(StyleRole.Chevron) { States = marks } })
            + Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(Title) { Role = TypeRole.Heading, MaxLines = 1, BoxSizing = width })
            + Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Key = toggleKey,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Header) { States = marks.Union(Open.Marks).Union(Borderless ? [StyleState.Borderless] : []) },
            BoxSizing = width,
            Behavior = Behavior.None with {
                Part = Open.Settable ? Some<Part>(new Part.Press(_ => Open.Edited(new Edit<bool>(EditPhase.Commit, static current => !current) { Value = open }))) : None,
                Help = Open.Refused.Map<View>(static error => new Text(error.Message) { Role = TypeRole.Note }),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Disclosure,
                Label = Title,
                Help = Open.Refused.Map(static error => error.Message) || Note || Open.Help,
                Expanded = open,
                Relations = new AccessRelations { Controls = bodyKey },
                Validation = Open.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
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
            Spoken = Spoken.Combine(Accessible.Derived with { Role = AccessRole.Group, Label = Title }),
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
        Seq<AccordionSection> sections = toSeq(Sections.DistinctBy(static section => section.Key)).Strict();
        Bound<HashSet<Key>> opened = Open with { Value = Open.Value.IfNone([]) };
        return new Flex(PhysicalAxis.Vertical, sections.Map((section, index) => {
            bool isOpen = opened.Value.Exists(keys => keys.Contains(section.Key));
            Bound<bool> sectionOpen = opened.Focused<bool>(keys => keys.Contains(section.Key),
                (keys, want) => (Exclusive, want) switch {
                    (true, true) => HashSet(section.Key),
                    (false, true) => keys.TryAdd(section.Key),
                    (_, false) => Collapsible ? keys.Remove(section.Key) : keys,
                }) with {
                Key = section.Key.Under(Open.Key),
                Name = section.Title,
                Settable = Open.Settable && !section.Disabled && (Collapsible || !isOpen),
                Help = section.Note,
            };
            return (View)new Disclosure(section.Title, sectionOpen, section.Content) {
                Icon = section.Icon,
                Note = section.Note,
                Actions = section.Actions,
                Borderless = Borderless,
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
