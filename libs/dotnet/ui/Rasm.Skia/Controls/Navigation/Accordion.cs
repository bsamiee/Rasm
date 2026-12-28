using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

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
