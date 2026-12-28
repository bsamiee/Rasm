using System.ComponentModel;
using Metal;
using Rasm.Imaging.Filtering;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DenoiseRequest(
    [property: Description("Four half or float channels over a tracked buffer, cleaned where they stand. Alpha stays as it is")] IMTLTexture Picture,
    DenoiseFilter Filter, DenoiseQuality Quality) {
    [Description("Base color of each pixel, at the size of the picture")]
    public Option<IMTLTexture> Albedo { get; init; }

    [Description("Unit normal of each pixel, at the size of the picture")]
    public Option<IMTLTexture> Normal { get; init; }

    [Description("Most memory the filter may take in MiB")]
    public Option<uint> MemoryBudgetMiB { get; init; }
}

public interface IDenoiser : IDisposable {
    [Description("Queues the work behind everything already committed and returns the wait for its outcome")]
    public Fin<Func<Fin<Unit>>> Denoise(DenoiseRequest request);
}
