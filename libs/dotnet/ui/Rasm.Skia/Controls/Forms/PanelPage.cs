using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanelPage(Option<View> Heading, Seq<View> Sections) : View.Component {
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public bool StickyHeading { get; init; }
    public Option<Sizing> HeadingWidth { get; init; }
    public Option<Sizing> ColumnWidth { get; init; }
    public Seq<View> HeaderExtras { get; init; }
    public Seq<View> Footer { get; init; }
    public Option<View> Hint { get; init; }
    public Option<StyleRole> FooterRole { get; init; } = StyleRole.Toolbar;
    public Gap Gap { get; init; } = Gap.Group;

    public override View Drawn(Context context) {
        bool horizontal = Axis == PhysicalAxis.Horizontal;
        Sizing width = ColumnWidth.IfNone(static () => new Sizing.Fixed(new Metric.Controls(12f)));
        Seq<View> heading = Heading.Map(head => (horizontal ? HeadingWidth : None)
            .Fold(head, static (view, sized) => view with { BoxSizing = view.BoxSizing with { Width = sized } })).ToSeq();
        Seq<View> sections = horizontal ? Sections.Map(section => section.BoxSizing.Width is Sizing.Fixed
            ? section : new Scroll(Axis.Cross, section.Stretched(Axis)) { BoxSizing = new BoxSizing(width, Sizing.Fill) }) : Sections;
        Seq<View> scrolling = StickyHeading ? sections : heading + sections;
        View content = scrolling is [var only] ? only : new Flex(Axis, scrolling) { Align = UnitPoint.Start, Gap = Gap }.Stretched(Axis.Cross);
        return new Flex(PhysicalAxis.Vertical, [
            .. StickyHeading ? heading : [],
            .. HeaderExtras,
            new Scroll(Axis, content).Grown(),
            .. FooterBar(Footer, FooterRole),
            .. Hint.ToSeq(),
        ]).Grown();
    }

    internal static Seq<View> FooterBar(Seq<View> items, Option<StyleRole> role)
        => items.IsEmpty ? [] : [Divider(PhysicalAxis.Vertical), new Flex(PhysicalAxis.Horizontal, items) {
            Key = new Key.Named(nameof(Footer)),
            Align = UnitPoint.Center,
            Style = role.Map(static held => new Look(held)).IfNone(Look.None),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
        }.Stretched(PhysicalAxis.Horizontal)];
}
