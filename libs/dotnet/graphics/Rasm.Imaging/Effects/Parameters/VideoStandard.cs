using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class VideoStandard {
    public static readonly VideoStandard Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly VideoStandard Rec709 = new("rec709", YbrConfiguration.Rec709);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    public static Transfer Encoding(EffectContext context) => context.Formed ? new Transfer.Linear() : context.Display.Encoding.Transfer;

    public Fin<PixelPass> Decomposed(PixelPass input, EffectContext context, Func<PixelPass, Fin<PixelPass>> planes) => VideoSignal.Decomposed(input, Ybr, Encoding(context), planes);
}
