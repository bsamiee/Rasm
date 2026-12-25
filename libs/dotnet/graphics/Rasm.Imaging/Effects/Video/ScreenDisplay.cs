using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScreenDisplay(
    [property: Description("Tube or panel that shows the picture")] DisplayMachine Machine,
    [property: Description("Eye or camera before the machine, its shutter and the light of the room")] Display_view View) : IEffect<ScreenDisplay>, IDomains<ScreenDisplay> {
    public static Seq<DomainRule<ScreenDisplay>> Domains { get; } = [
        DomainRule.Of(static (ScreenDisplay state) => state.View.zoom, static _ => Scale.Free.Above(0d) with { Usual = Some((0.8d, 12d)) }),
    ];

    public static ScreenDisplay Default { get; } = Of(display_tube_pvm_20m4u);

    public static Seq<EffectLook<ScreenDisplay>> Looks { get; } = MediaRecords.Looks<ScreenDisplay, Display_tube>(Of) + MediaRecords.Looks<ScreenDisplay, Display_panel>(Of);

    public static ScreenDisplay Of(Display_tube tube) => new(new DisplayMachine.Tube(tube), display_view_front);

    public static ScreenDisplay Of(Display_panel panel) => new(new DisplayMachine.Panel(panel), panel.Lit);

    [Description("Gives the face the shape of the picture, off to keep the size of the machine")]
    public bool Fitted { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => View.shutter > 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        return Some<EffectResult>(context.Field(new ProceduralField.DisplayFace(
            input.Converted(context.Encoding, light), Fitted ? Machine.Fitted(context.Extent) : Machine, View.After(Clock.At(context).Time, Machine.Screen.rate))).Converted(light, context.Encoding));
    }
}
