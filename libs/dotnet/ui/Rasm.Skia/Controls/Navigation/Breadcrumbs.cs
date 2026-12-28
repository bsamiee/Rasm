using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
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
        return path.IsEmpty ? new Layers() : new Overflowing(PhysicalAxis.Horizontal, path.Map<View>((crumb, index) => Segment(crumb, index, path.Count)), hidden =>
            new Flex(PhysicalAxis.Horizontal,
                Tabs.Overflow(hidden, new Interaction.Choose(hidden) { Activated = Some(Pressed) }, key => Pressing(path.Find(crumb => crumb.Key == key)
                    .IfNone(() => new Destination(key, new Item<Key>(key.Identifier)))) with { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }, culture),
                s_separator)) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(path.Head, path.Last).Somes().Map(static crumb => crumb.Key)),
            Style = ElementStyle.None with { States = [StyleState.Borderless] },
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        };
    }

    private Flex Pressing(Destination crumb)
        => crumb.Face.Lined(TypeRole.Label, sectioned: true) with {
            Behavior = Behavior.None with { Interaction = crumb.Enabled ? Some<Interaction>(new Interaction.Press(_ => Pressed(crumb.Key))) : None },
        };

    private Flex Segment(Destination crumb, int index, int count) {
        bool current = index + 1 == count;
        return new Flex(PhysicalAxis.Horizontal,
            Seq<View>(Pressing(crumb) with {
                Key = new Key.Named("Crumb").Under(crumb.Key),
                Style = new(StyleRole.Button) { States = [.. current ? [StyleState.Chosen] : Seq<StyleState>(), .. crumb.Enabled ? [] : Seq(StyleState.Disabled)] },
                Accessibility = new() {
                    Role = AccessibilityRole.Button,
                    Label = crumb.Face.Name,
                    PositionInSet = index + 1, SetSize = count, Selected = current,
                },
            })
            + crumb.Actions
            + (current ? [] : Seq(s_separator))) {
            Key = crumb.Key,
        };
    }
}
