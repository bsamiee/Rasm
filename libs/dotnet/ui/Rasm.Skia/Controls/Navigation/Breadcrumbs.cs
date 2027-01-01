using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Breadcrumbs(Seq<Destination> Path, Func<Key, IO<Unit>> Pressed) : View.Component {
    private static readonly View s_separator = CommandAppearance.Chevron(UnitPoint.Trailing);

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Seq<Destination> path = Path.Map(crumb => crumb with { Face = crumb.Face.In(culture) }).Strict();
        HashMap<Key, Destination> byKey = Keyed.Index(path.Map(static crumb => (crumb.Key, crumb)));
        return path.IsEmpty ? new Layers() : new Overflowing(PhysicalAxis.Horizontal, path.Map<View>((crumb, index) => Segment(crumb, index, path.Count)), hidden =>
            new Flex(PhysicalAxis.Horizontal,
                Tabs.Overflow(hidden, byKey, new Interaction.Choose(hidden) { Activated = Some(Pressed) }, culture),
                s_separator)) {
            FromStart = true,
            Kept = toHashSet((Seq(path.Head, path.Last).Somes() + path.Filter(static crumb => crumb.Face.Pinned)).Map(static crumb => crumb.Key)),
            Style = ElementStyle.None with { States = [StyleState.Borderless] },
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        };
    }

    private Flex Segment(Destination crumb, int index, int count) {
        bool current = index + 1 == count;
        return new Flex(PhysicalAxis.Horizontal,
            Seq<View>(crumb.Face.Lined(TypeRole.Label, sectioned: true) with {
                Behavior = Behavior.None with { Interaction = crumb.Enabled ? Some<Interaction>(new Interaction.Press(_ => Pressed(crumb.Key))) : None },
                Key = new Key.Named("Crumb").Under(crumb.Key),
                Style = new(StyleRole.Button) { States = crumb.Face.Marks.Union(CommandAppearance.Marks(current, crumb.Enabled)) },
                Accessibility = new() {
                    Role = AccessibilityRole.Button,
                    Label = crumb.Face.Name,
                    Help = crumb.Face.Note,
                    PositionInSet = index + 1, SetSize = count, Selected = current,
                },
            })
            + crumb.Actions
            + (current ? [] : Seq(s_separator))) {
            Key = crumb.Key,
        };
    }
}
