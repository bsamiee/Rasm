using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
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
        float turn = float.RadiansToDegrees(float.Atan2(toward.Y, toward.X)) + (collapsed ? 180f : 0f);
        return state == PanelState.Closed ? Empty : Buttons.Pressable([new Layers { Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(turn) } }],
            Panel.Settable ? Some<Interaction>(new Interaction.Press(_ => Panel.Write(EditPhase.Commit, collapsed ? PanelState.Docked : PanelState.Collapsed))) : None,
            Accessible.Derived with { Label = Readout.Words.Write(context.Format.Culture, collapsed ? "Panel.Show" : "Panel.Hide"), Expanded = !collapsed },
            DisclosureState.Marks(collapsed, Panel.Settable), StyleRole.EdgeHandle) with { Key = Panel.Key };
    }
}
