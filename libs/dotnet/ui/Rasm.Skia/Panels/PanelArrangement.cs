using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EdgeHandle : View.Component {
    public Bound<PanelState> Panel { get; init; }
    public UnitPoint Edge { get; init; }

    public EdgeHandle(Bound<PanelState> panel, UnitPoint edge) => (Panel, Edge, Style) = (panel, edge, new ElementStyle(StyleRole.Flex));

    public override View Build(BuildContext context) {
        PanelState state = Panel.Value.IfNone(PanelState.Docked);
        bool collapsed = state == PanelState.Collapsed;
        Vector2 toward = Edge.Vector - UnitPoint.Center.Vector;
        float turn = float.RadiansToDegrees(float.Atan2(toward.Y, toward.X)) + (collapsed != context.RightToLeft ? 180f : 0f);
        return state == PanelState.Closed ? Empty : Buttons.Pressable([new Layers { Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(turn) } }],
            Panel.Settable ? Some<Interaction>(new Interaction.Press(_ => Panel.Write(EditPhase.Commit, collapsed ? PanelState.Docked : PanelState.Collapsed))) : None,
            new AccessibilityProperties { Label = Readout.Words.Write(context.Format.Culture, collapsed ? "Panel.Show" : "Panel.Hide"), Expanded = !collapsed },
            DisclosureState.Marks(collapsed, Panel.Settable), StyleRole.EdgeHandle) with { Key = Panel.Key };
    }
}

[SmartEnum]
public sealed partial class PanelPart {
    [Description("Tools of the interface, to switch between")]
    public static readonly PanelPart Switcher = new();
    [Description("Field that filters the content. After another part it rests as its magnifier and opens over that part")]
    public static readonly PanelPart Search = new();
    public static readonly PanelPart Heading = new();
    [Description("Actions of the tool, with their names where they have a line of their own")]
    public static readonly PanelPart Actions = new();
    [Description("Commands of the whole interface")]
    public static readonly PanelPart Commands = new();
    [Description("Button that moves the panel between its dock and the view")]
    public static readonly PanelPart Dock = new();
    [Description("Groups of the tool, which scroll while the other parts stay")]
    public static readonly PanelPart Content = new();
    public static readonly PanelPart Divider = new();
}

[Description("Parts of a panel from top to bottom, the parts of one line side by side, and the room the panel takes at its place")]
public sealed record PanelArrangement(Place Place) {
    public Seq<Seq<PanelPart>> Lines { get; init; } = [
        [PanelPart.Switcher, PanelPart.Search],
        [PanelPart.Heading, PanelPart.Actions],
        [PanelPart.Content],
    ];
    [Description("Tabs name the tools while there is room, Icons never do, and List stands them below one another")]
    public Arrangement Switcher { get; init; } = new Arrangement.Tabs();
    [Description("Side of the whole panel the switcher takes, in place of its line")]
    public Option<Side> SwitcherSide { get; init; }
    [Description("Width of a column of content. Its least width decides how many stand side by side, and unstated there is one")]
    public Option<Sizing> Column { get; init; }
    public StyleLength Gap { get; init; } = Styling.Gap.Cell;
    public Sizing Width { get; init; } = Sizing.Content;
    public Sizing Height { get; init; } = Sizing.Content;
    [Description("Most of the height of the view the panel covers")]
    public Fraction MaxHeight { get; init; } = Fraction.MaxValue;
}

[Description("What stays in the view while the panel is away")]
public closed record CollapsedPanel {
    [Description("Handle at the edge of the view that brings the panel back")]
    public sealed record Handle : CollapsedPanel;

    [Description("Tools as icons, each opening beside its icon and closing on a second press")]
    public sealed record Icons : CollapsedPanel {
        [Description("Where the icons stand, in place of the edge the panel left")]
        public Option<Place> At { get; init; }
        public Option<PhysicalAxis> Axis { get; init; }
        public ToolbarStyle Style { get; init; } = new() { Labels = LabelPresentation.IconOnly };
        [Description("Whether the icons stand in the view while the panel is docked or closed as well")]
        public bool Stays { get; init; }
        [Description("Panel an icon opens. A place other than beside the icon keeps it there")]
        public PanelArrangement Flyout { get; init; } = new(new Place.Beside()) {
            Lines = [
                [PanelPart.Heading, PanelPart.Search, PanelPart.Dock],
                [PanelPart.Content],
                [PanelPart.Actions],
            ],
        };
    }
}
