using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public abstract partial record ProceduralField {
    public sealed record Fog(
        Projection Lens, PixelPass Depth, ColorRamp Colors, ColorEncoding Encoding, NoiseSource Source, float Variation, double Time, Matrix3x2 Frame, HashSeed Seed, Extinction Extinction)
        : ProceduralField;

    public sealed record Starfield(
        NoiseBasis Stars, ColorRamp StarColors, float StarScale, float StarRadius, float StarExposure, float Twinkle, float TwinkleRate, NoiseSource Nebula, ColorRamp NebulaColors,
        float NebulaDensity, float NebulaExposure, ColorEncoding Encoding, double Time, Matrix3x2 Frame, HashSeed Seed) : ProceduralField;
}
