using System.ComponentModel;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanelDisplay([property: Description("Cells, light, glass and view of the panel")] Display_panel Panel) : IEffect<PanelDisplay> {
    public static PanelDisplay Default { get; } = new(display_panel_desktop_lcd);
    public static PanelDisplay PentileOled { get; } = new(display_panel_pixel_2_oled);
    public static PanelDisplay LightWall { get; } = new(display_panel_light_wall);
    public static PanelDisplay GameBoy { get; } = new(display_panel_game_boy);
    public static PanelDisplay ElectronicPaper { get; } = new(display_panel_carta);

    [Description("Gives the face the shape of the picture, off to keep the size of the panel")]
    public bool Fitted { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Panel.exposure.duration > 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(input.Recolored(context.Encoded(context.Field(new ProceduralField.PanelFace(context.Decoded(input), Panel with {
            face = Fitted ? Panel.face.Fitted(context.Extent) : Panel.face,
            exposure = Panel.exposure.After(Clock.At(context).Time),
        })))));
}
