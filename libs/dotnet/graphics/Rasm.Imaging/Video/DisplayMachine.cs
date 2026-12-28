using System.ComponentModel;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DisplayMachine {
    [Description("Cathode ray tube, its beam, mask, phosphor and glass")]
    public sealed record Tube(Display_tube Set) : DisplayMachine;

    [Description("Liquid crystal, light-emitting, segment, dot matrix or paper panel")]
    public sealed record Panel(Display_panel Set) : DisplayMachine;

    public Display_screen Screen => this switch { Tube { Set: var tube } => tube.screen, Panel { Set: var panel } => panel.screen };

    public DisplayMachine Fitted(PixelExtent picture)
        => this switch {
            Tube { Set: var tube } => new Tube(tube with { screen = tube.screen.Fitted(picture) }),
            Panel { Set: var panel } => new Panel(panel with { screen = panel.screen.Fitted(picture) }),
        };
}
