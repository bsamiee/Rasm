using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationPicture(fire_layer Layer, IMTLTexture Target) {
    public Option<FluidSimulation> Fluid { get; init; }
    public Option<ParticleSimulation> Particles { get; init; }
    public picture_grains Grains { get; init; }
    public uint LightCells { get; init; } = 24u;
    public Option<IMTLTexture> Background { get; init; }
    public Option<IMTLTexture> Depth { get; init; }
    public Option<IMTLTexture> Radiance { get; init; }
    public Option<IMTLTexture> Transmission { get; init; }
    public Option<IMTLTexture> Deflection { get; init; }
}
