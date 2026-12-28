using System.ComponentModel;
using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Grains over a picture and inside the smoke around them, which a plan of volumes draws first")]
public sealed record GrainPicture(picture_scene Scene, ParticleSimulation Particles, [property: Description("Texture that receives the finished picture")] IMTLTexture Target) {
    [Description("Picture of what lies behind")]
    public Option<IMTLTexture> Background { get; init; }

    [Description("Depth of that picture, which hides what lies beyond it")]
    public Option<IMTLTexture> Depth { get; init; }

    [Description("Light of the volumes around the grains")]
    public Option<IMTLTexture> Light { get; init; }

    [Description("Share of light those volumes let pass")]
    public Option<IMTLTexture> Transmission { get; init; }

    [Description("Light of the volumes up to each slice of distance")]
    public Option<IMTLTexture> FroxelLight { get; init; }

    [Description("Share of light that passes up to each slice")]
    public Option<IMTLTexture> FroxelTransmission { get; init; }

    [Description("Light that arrives inside the volumes, in place of the sun and the sky")]
    public Option<IMTLTexture> FroxelFluence { get; init; }
}
