using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
public readonly record struct NoiseTerms(
    float ScaleX, float ScaleY, float DriftX, float DriftY, float Lift, Octaves Octaves, float Distortion, float First, float Second, float Third, uint Basis, int Dimensions, uint Variant, uint Profile) {
    public static NoiseTerms Of(NoiseSource source, float time) =>
        Of(source.Basis) with { ScaleX = source.ScaleX, ScaleY = source.ScaleY, DriftX = source.DriftX * time, DriftY = source.DriftY * time, Lift = source.Evolution * time };

    public static NoiseTerms Of(NoiseBasis basis) =>
        basis.Switch(
            new NoiseTerms { ScaleX = 1f, ScaleY = 1f, Basis = KernelCodes.Code(basis) },
            perlin: static (terms, perlin) => terms with {
                Octaves = perlin.Octaves,
                Distortion = perlin.Distortion,
                First = perlin.Offset,
                Second = perlin.Gain,
                Dimensions = perlin.Dimensions.Key,
                Variant = KernelCodes.Ordinal(Fractal.Items, perlin.Fractal),
            },
            voronoi: static (terms, voronoi) => terms with {
                Octaves = voronoi.Noise.Octaves,
                First = voronoi.Noise.Exponent,
                Second = voronoi.Noise.Randomness,
                Third = voronoi.Noise.Smoothness,
                Dimensions = voronoi.Noise.Dimensions.Key,
                Variant = KernelCodes.Ordinal(VoronoiFeature.Items, voronoi.Noise.Feature),
            },
            gabor: static (terms, gabor) => terms with {
                First = gabor.Frequency,
                Second = gabor.Anisotropy,
                Third = (float)gabor.Orientation.Radians.ToDouble(),
                Dimensions = gabor.Dimensions.Key,
            },
            magic: static (terms, magic) => terms with {
                Distortion = magic.Noise.Distortion,
                Dimensions = NoiseDimensions.Three.Key,
                Variant = (uint)magic.Noise.Depth,
            },
            wave: static (terms, wave) => terms with {
                Octaves = wave.Octaves,
                Distortion = wave.Distortion,
                First = (float)wave.Phase.Radians.ToDouble(),
                Second = wave.DetailScale,
                Dimensions = wave.Dimensions.Key,
                Variant = KernelCodes.Ordinal(WaveForm.Items, wave.Form),
                Profile = KernelCodes.Ordinal(WaveProfile.Items, wave.Profile),
            },
            white: static (terms, white) => terms with { Dimensions = white.Dimensions.Key });
}
