using Metal;
using Rasm.Imaging.Shading;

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

public sealed record FogPicture(atmosphere_fog Fog, IMTLTexture Radiance, IMTLTexture Transmission) {
    public Seq<metal_local_light> Lamps { get; init; }
    public Option<IMTLTexture> Density { get; init; }
    public Option<IMTLTexture> Depth { get; init; }
    public Option<IMTLTexture> Sunward { get; init; }
}
