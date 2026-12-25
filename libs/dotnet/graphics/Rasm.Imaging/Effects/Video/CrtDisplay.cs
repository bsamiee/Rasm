using System.ComponentModel;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects.Video;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CrtDisplay([property: Description("Beam, mask, phosphors, glass and view of the set")] Display_tube Tube) : IEffect<CrtDisplay> {
    public static CrtDisplay Default { get; } = new(display_tube_pvm_20m4u);
    public static CrtDisplay ComputerMonitor { get; } = new(display_tube_gdm_fw900);
    public static CrtDisplay HomeComputer { get; } = new(display_tube_1084s);
    public static CrtDisplay LivingRoom { get; } = new(display_tube_television_27_inch);
    public static CrtDisplay DeltaGun { get; } = new(display_tube_delta_gun);
    public static CrtDisplay CompactMonochrome { get; } = new(display_tube_macintosh);
    public static CrtDisplay GreenTerminal { get; } = new(display_tube_terminal_p39);

    [Description("Gives the face the shape of the picture, off to keep the size of the set")]
    public bool Fitted { get; init; } = true;

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Tube.exposure.duration > 0f ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Some<EffectResult>(input.Recolored(context.Encoded(context.Field(new ProceduralField.TubeFace(context.Decoded(input), Tube with {
            face = Fitted ? Tube.face.Fitted(context.Extent) : Tube.face,
            exposure = Tube.exposure.After(Clock.At(context).Time),
        })))));
}
