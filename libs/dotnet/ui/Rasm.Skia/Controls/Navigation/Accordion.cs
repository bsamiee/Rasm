using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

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
