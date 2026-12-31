using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EdgeHandle : View.Component {
    public Bound<PanelState> Panel { get; init; }
    public UnitPoint Edge { get; init; }

    public EdgeHandle(Bound<PanelState> panel, UnitPoint edge) => (Panel, Edge, Style) = (panel, edge, new ElementStyle(StyleRole.Flex));

    public override View Build(BuildContext context) {
        PanelState state = Panel.Value.IfNone(PanelState.Docked);
        bool collapsed = state == PanelState.Collapsed;
        UnitPoint toward = collapsed ? new(Edge.X.Complement, Edge.Y.Complement) : Edge;
        return state == PanelState.Closed ? Empty : Buttons.Pressable([CommandAppearance.Chevron(context.RightToLeft ? toward with { X = toward.X.Complement } : toward)],
            Panel.Settable ? Some<Interaction>(new Interaction.Press(_ => Panel.Write(EditPhase.Commit, collapsed ? PanelState.Docked : PanelState.Collapsed))) : None,
            new AccessibilityProperties { Label = Readout.Words.Write(context.Format.Culture, collapsed ? "Panel.Show" : "Panel.Hide"), Expanded = !collapsed },
            collapsed ? [StyleState.Chosen] : [], StyleRole.EdgeHandle) with { Key = Panel.Key };
    }
}

[SmartEnum]
public sealed partial class PanelPart {
    public static readonly PanelPart Switcher = new();
    public static readonly PanelPart Search = new();
    public static readonly PanelPart Heading = new();
    public static readonly PanelPart Actions = new();
    public static readonly PanelPart Commands = new();
    public static readonly PanelPart Dock = new();
    public static readonly PanelPart Content = new();
    public static readonly PanelPart Divider = new();
}

public sealed record PanelArrangement(Place Place) {
    public Seq<Seq<PanelPart>> Lines { get; init; } = [
        [PanelPart.Switcher, PanelPart.Search],
        [PanelPart.Heading, PanelPart.Actions],
        [PanelPart.Content],
    ];

    public Arrangement Switcher { get; init; } = new Arrangement.Tabs();
    public Option<Side> SwitcherSide { get; init; }
    public Option<Sizing> Column { get; init; }
    public StyleLength Gap { get; init; } = Styling.Gap.Cell;
    public Sizing Width { get; init; } = Sizing.Content;
    public Sizing Height { get; init; } = Sizing.Content;
    public Fraction MaxHeight { get; init; } = Fraction.MaxValue;
}

public closed record CollapsedPanel {
    public sealed record Handle : CollapsedPanel;

    public sealed record Icons : CollapsedPanel {
        public Option<Place> At { get; init; }
        public Option<PhysicalAxis> Axis { get; init; }
        public ToolbarStyle Style { get; init; } = new() { Labels = LabelPresentation.IconOnly };
        public bool Stays { get; init; }
        public PanelArrangement Flyout { get; init; } = new(new Place.Beside()) {
            Lines = [
                [PanelPart.Heading, PanelPart.Search, PanelPart.Dock],
                [PanelPart.Content],
                [PanelPart.Actions],
            ],
        };
    }
}
