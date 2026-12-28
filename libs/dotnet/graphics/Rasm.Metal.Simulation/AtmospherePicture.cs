using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record AtmospherePicture(atmosphere_scene Scene) {
    public Option<IMTLTexture> Sky { get; init; }
    public Option<IMTLTexture> Clouds { get; init; }
    public Option<IMTLTexture> Radiance { get; init; }
    public Option<IMTLTexture> Transmission { get; init; }
    public Option<IMTLTexture> Sunlight { get; init; }
    public Option<IMTLTexture> Panorama { get; init; }
    public Option<IMTLTexture> Depth { get; init; }
}
