using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Breadcrumbs(Seq<Key> Path, Func<Key, Item<Key>> Face, Func<Key, IO<Unit>> Pressed) : View.Component {
    private static readonly View s_separator = new Layers { Style = StyleRole.Chevron };

    public override View Drawn(Context context)
        => Path.IsEmpty ? new Layers() : new Overflowing(PhysicalAxis.Horizontal, Path.Map<View>((key, index) => Segment(key, index, context)), hidden => new Flex(PhysicalAxis.Horizontal,
            Tabs.Overflow(hidden, new Part.Choose(hidden) { Activated = Some(Pressed) }, key => Tabs.Faced(Face(key).In(context.Format.Culture)) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
            }, context.Format.Culture),
            s_separator)) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(Path.Head, Path.Last).Somes()),
            Style = ElementStyle.None with { States = [StyleState.Borderless] },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        };

    private Flex Segment(Key key, int index, Context context) {
        bool current = index + 1 == Path.Count;
        Item<Key> face = Face(key).In(context.Format.Culture);
        return new Flex(PhysicalAxis.Horizontal,
            Seq<View>(Tabs.Faced(face) with {
                Key = new Key.Named("Crumb").Under(key),
                Style = new(StyleRole.Button) { States = current ? [StyleState.Chosen] : [] },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Button,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Path.Count, Selected = current },
                },
            })
            + (current ? [] : Seq(s_separator))) {
            Key = key,
        };
    }
}
