using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PotentialPicture(potential_problem Problem, IMTLTexture Result) {
    public uint Cycles { get; init; } = 8u;
    public Option<IMTLTexture> Source { get; init; }
    public Option<IMTLTexture> Slopes { get; init; }
    public Option<IMTLTexture> Guide { get; init; }
    public Option<IMTLTexture> Mask { get; init; }
    public Option<IMTLTexture> Held { get; init; }
}
