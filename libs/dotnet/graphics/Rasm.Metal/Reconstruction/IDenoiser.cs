using System.ComponentModel;
using Metal;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DenoiseRequest(
    [property: Description("Four half or float channels that Metal tracks")] IMTLTexture Picture,
    [property: Description("Its guides have the size of the picture")] DenoiseFilter<IMTLTexture> Filter,
    DenoiseQuality Quality) {
    [Description("Texture of the same size and format as the picture, unset to write over the picture. Alpha stays that of the picture")]
    public Option<IMTLTexture> Output { get; init; }

    [Description("Most memory the filter may take in MiB")]
    public Option<uint> MemoryBudgetMiB { get; init; }
}

public interface IDenoiser : IDisposable {
    [Description("Cleans the picture on a queue of its own and ends when the GPU has let go of every texture, also when cancelled. Nothing else uses them until then")]
    public IO<Unit> Denoise(DenoiseRequest request);
}
