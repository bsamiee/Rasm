using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using static Rasm.Imaging.Media.DisplayTypes;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScreenDisplay(
    [property: Description("Tube, panel, LED wall, sheet of electronic paper or projector that shows the picture")] imaging_display Display,
    [property: Description("Eye or camera before the display, its shutter and the light of the room")] Display_view View) : IEffect<ScreenDisplay>, IDomains<ScreenDisplay> {
    public static Seq<DomainRule<ScreenDisplay>> Domains { get; } = [
        DomainRule.Of(static (ScreenDisplay state) => state.View.zoom, static _ => Scale.Free.Above(0d) with { Usual = Some((0.8d, 12d)) }),
    ];

    public static ScreenDisplay Default { get; } = Of(display_tube_pvm_20m4u);

    public static Seq<EffectLook<ScreenDisplay>> Looks { get; } = MediaRecords.Looks<ScreenDisplay, imaging_display>(typeof(DisplayTypes), Of);

    [Description("The display with a view that sees its picture, in a room bright enough for one that gives no light")]
    public static ScreenDisplay Of(imaging_display display) => new(display, imaging_display_view(display));

    [Description("Gives the face the shape of the picture, off to keep the size of the display")]
    public bool Fitted { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => View.shutter > 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        return Some<EffectResult>(context.Field(new PlayedVideo(
            input.Converted(context.Encoding, light), Display: Fitted ? imaging_display_fitted(Display, context.Extent.Width, context.Extent.Height) : Display, View: View) {
            Time = Clock.At(context).Time,
        }).Converted(light, context.Encoding));
    }
}
