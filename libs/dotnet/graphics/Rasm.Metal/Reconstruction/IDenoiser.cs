using System.ComponentModel;
using Metal;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDenoiser : IDisposable {
    [Description("Cleans a picture of four half or float channels that Metal tracks, guides of its size beside it, on a queue of its own. Without an output of the same size and format it writes over the picture, "
        + "whose alpha stays. It ends when the GPU has let go of every texture, also when cancelled, and nothing else uses them until then")]
    public IO<Unit> Denoise(IMTLTexture picture, DenoiseFilter<IMTLTexture> filter, DenoiseQuality quality, Option<IMTLTexture> output = default, Option<uint> memoryBudgetMiB = default);

    [Description("How far a picture is read around a pixel, for cleaning it in windows that share one input scale")]
    public Fin<EffectReach> Reach(GuidePrefilter prefilter);
}
