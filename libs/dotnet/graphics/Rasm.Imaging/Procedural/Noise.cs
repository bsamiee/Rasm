using System.Globalization;
using System.Numerics;
using System.Text.Json.Serialization;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct HashSeed(int Seed, uint Period, uint Stream);

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Octaves {
    public float Detail { get; }
    public float Roughness { get; }
    public float Lacunarity { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float detail, ref float roughness, ref float lacunarity) =>
        validationError = detail is >= 0f and <= 15f && roughness is >= 0f and <= 1f && lacunarity is > 0f and <= 1000f && float.IsFinite(float.Pow(lacunarity, float.Ceiling(detail)))
            ? null
            : Fault.Of(ImagingReason.Range, (detail, roughness, lacunarity));
}

[SmartEnum<int>]
public sealed partial class NoiseDimensions {
    public static readonly NoiseDimensions One = new(1);
    public static readonly NoiseDimensions Two = new(2);
    public static readonly NoiseDimensions Three = new(3);
    public static readonly NoiseDimensions Four = new(4);
}

[SmartEnum<string>]
public sealed partial class Fractal {
    public static readonly Fractal Fbm = new("fbm");
    public static readonly Fractal Multifractal = new("multifractal");
    public static readonly Fractal HeteroTerrain = new("hetero-terrain");
    public static readonly Fractal HybridMultifractal = new("hybrid-multifractal");
    public static readonly Fractal RidgedMultifractal = new("ridged-multifractal");
}

[SmartEnum<string>]
public sealed partial class VoronoiFeature {
    public static readonly VoronoiFeature F1 = new("f1");
    public static readonly VoronoiFeature F2 = new("f2");
    public static readonly VoronoiFeature DistanceToEdge = new("distance-to-edge");
    public static readonly VoronoiFeature NSphereRadius = new("n-sphere-radius");
}

[SmartEnum<string>]
public sealed partial class WaveProfile {
    public static readonly WaveProfile Sine = new("sine");
    public static readonly WaveProfile Saw = new("saw");
    public static readonly WaveProfile Triangle = new("triangle");
    public static readonly WaveProfile Square = new("square");
}

[SmartEnum<string>]
public sealed partial class WaveType {
    public static readonly WaveType Bands = new("bands");
    public static readonly WaveType Rings = new("rings");
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class MagicNoise {
    public int Depth { get; }
    public float Distortion { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int depth, ref float distortion) =>
        validationError = depth is >= 0 and <= 10 && float.IsFinite(distortion) ? null : Fault.Of(ImagingReason.Range, (depth, distortion));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class VoronoiNoise {
    public NoiseDimensions Dimensions { get; }
    public Octaves Octaves { get; }
    public VoronoiFeature Feature { get; }
    public float Exponent { get; }
    public float Randomness { get; }
    public float Smoothness { get; }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref VoronoiFeature feature, ref float exponent, ref float randomness, ref float smoothness) {
        bool scaled = float.IsNormal(float.Pow(octaves.Lacunarity, float.Ceiling(octaves.Detail)));
        bool averaged = scaled && exponent > 0f && float.IsNormal(exponent);
        validationError = randomness is >= 0f and <= 1f && smoothness >= 0f && float.IsFinite(smoothness) && float.IsFinite(exponent)
            && feature.Map(f1: averaged, f2: averaged, distanceToEdge: scaled, nSphereRadius: true)
                ? null
                : Fault.Of(ImagingReason.Degenerate, (feature, octaves, exponent, randomness, smoothness));
    }
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class PerlinNoise {
    public NoiseDimensions Dimensions { get; }
    public Octaves Octaves { get; }
    public float Distortion { get; }
    public Fractal Fractal { get; }
    public float Offset { get; }
    public float Gain { get; }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref float distortion, ref Fractal fractal, ref float offset, ref float gain) {
        double peak = dimensions.Map(
            one: GradientNoise.rasm_metal_gradient_scale_one * GradientNoise.rasm_metal_largest_slope_one, two: GradientNoise.rasm_metal_gradient_scale_two * GradientNoise.rasm_metal_largest_slope_two,
            three: GradientNoise.rasm_metal_gradient_scale_three * GradientNoise.rasm_metal_largest_slope_three, four: GradientNoise.rasm_metal_gradient_scale_four * GradientNoise.rasm_metal_largest_slope_four);
        validationError = float.IsFinite(offset) && float.IsFinite(gain) && double.Abs(distortion) * peak <= float.MaxValue && Bound(peak, octaves, fractal, offset) <= float.MaxValue
            ? null
            : Fault.Of(ImagingReason.Range, (dimensions, octaves, distortion, fractal, offset, gain));
    }

    private static double Bound(double peak, Octaves octaves, Fractal fractal, float offset) {
        double reach = peak + double.Abs(offset);
        Seq<(int Octave, double Weight, double Amplitude)> folds = toSeq(Range(0, (int)float.Ceiling(octaves.Detail) + 1))
            .Map(octave => (octave, double.Min(1d, octaves.Detail - octave + 1d), double.Pow(octaves.Roughness, octave)));
        return fractal.Map(
            fbm: folds.Fold(0d, static (sum, fold) => sum + fold.Amplitude) * peak,
            multifractal: Product(1d),
            heteroTerrain: Product(0d),
            hybridMultifractal: folds.Fold(0d, static (sum, fold) => sum + (fold.Weight * fold.Amplitude)) * reach,
            ridgedMultifractal: folds.Filter(static fold => fold.Weight >= 1d).Fold(0d, static (sum, fold) => sum + fold.Amplitude) * reach * reach);

        double Product(double lead) => folds.Fold(1d, (product, fold) => product * ((fold.Octave is 0 ? lead : 1d) + (fold.Weight * fold.Amplitude * reach)));
    }
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GaborNoise {
    public NoiseDimensions Dimensions { get; }
    public float Frequency { get; }
    public float Anisotropy { get; }
    public Angle Orientation { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref float frequency, ref float anisotropy, ref Angle orientation) =>
        validationError = frequency >= 0f && float.IsFinite(frequency) && anisotropy is >= 0f and <= 1f && double.IsFinite(orientation.Radians)
            ? null
            : Fault.Of(ImagingReason.Range, (dimensions, frequency, anisotropy, orientation));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class WaveNoise {
    public NoiseDimensions Dimensions { get; }
    public Octaves Octaves { get; }
    public float Distortion { get; }
    public WaveType WaveType { get; }
    public WaveProfile Profile { get; }
    public Angle Phase { get; }
    public float DetailScale { get; }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref float distortion, ref WaveType waveType, ref WaveProfile profile, ref Angle phase, ref float detailScale) =>
        validationError = distortion is >= -1000f and <= 1000f && detailScale is >= -1000f and <= 1000f && phase.Radians.ToDouble() is >= -1000d and <= 1000d
            ? null
            : Fault.Of(ImagingReason.Range, (distortion, phase, detailScale));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(Perlin), nameof(Perlin))]
[JsonDerivedType(typeof(Voronoi), nameof(Voronoi))]
[JsonDerivedType(typeof(Gabor), nameof(Gabor))]
[JsonDerivedType(typeof(Magic), nameof(Magic))]
[JsonDerivedType(typeof(Wave), nameof(Wave))]
[JsonDerivedType(typeof(White), nameof(White))]
public abstract partial record NoiseBasis {
    public sealed record Perlin(PerlinNoise Noise) : NoiseBasis {
        public static Perlin Default { get; } = new(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(2f, 0.5f, 2f), 0f, Fractal.Fbm, 0f, 1f));
        public static Perlin Plain { get; } = Default.Noise switch {
            var noise => new(PerlinNoise.Create(noise.Dimensions, Octaves.Create(0f, noise.Octaves.Roughness, noise.Octaves.Lacunarity), noise.Distortion, noise.Fractal, noise.Offset, noise.Gain)),
        };
    }

    public sealed record Voronoi(VoronoiNoise Noise) : NoiseBasis {
        public static Voronoi Default { get; } = new(VoronoiNoise.Create(NoiseDimensions.Three, Perlin.Default.Noise.Octaves, VoronoiFeature.F1, 2f, 1f, 0f));
    }

    public sealed record Gabor(GaborNoise Noise) : NoiseBasis;

    public sealed record Magic(MagicNoise Noise) : NoiseBasis;

    public sealed record Wave(WaveNoise Noise) : NoiseBasis {
        public static Wave Default { get; } = new(WaveNoise.Create(NoiseDimensions.Three, Perlin.Default.Noise.Octaves, 0f, WaveType.Bands, WaveProfile.Sine, Angle.Zero, 1f));
    }

    public sealed record White(NoiseDimensions Dimensions) : NoiseBasis {
        public static White Default { get; } = new(NoiseDimensions.Three);
    }
}

public sealed record VortexField(int Arms, Angle Twist, ShortSideLength Radius, float Tunnel, float Spin) {
    public static VortexField Default { get; } = new(1, Angle.FromRadians(2.8d), ShortSideLength.Create(0.5f), 0.6f, 1f / float.Tau);

    public float Turns(double time) =>
        (Spin * time) switch {
            var turns => ((turns % 1d) + (double.FusedMultiplyAdd(Spin, time, -turns) % 1d)) switch { var phase => (float)(phase - double.Floor(phase)) },
        };
}

public sealed record FieldEnvelope(ShortSideLength Width, ShortSideLength Height) {
    public static FieldEnvelope Default { get; } = new(ShortSideLength.Create(1f), ShortSideLength.Create(1f));
}

public sealed record NoiseSource(NoiseBasis Basis, ShortSideLength ScaleX, ShortSideLength ScaleY, float DriftX, float DriftY, float Evolution) {
    public static NoiseSource Default { get; } = new(NoiseBasis.Perlin.Default, ShortSideLength.Create(1f), ShortSideLength.Create(1f), 0f, 0f, 0f);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ProceduralField {
    public sealed record Normals(HashSeed Seed, Option<int> Lines) : ProceduralField;

    public sealed record Tiled(PixelPass Tile, Matrix3x2 Frame, Option<HashSeed> Seed) : ProceduralField;

    public sealed record Spectral(double Exponent, double Scale, double Density, HashSeed Seed) : ProceduralField;

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record Spread(PointSpread Function) : ProceduralField;

    public sealed record Surface(GlassSurface Glass, float Scale, float Time, HashSeed Seed) : ProceduralField;

    public sealed record Glyphs : ProceduralField {
        private Glyphs(string characters, Seq<string> elements, string font, double cell) => (Characters, Elements, Font, Cell) = (characters, elements, font, cell);

        public string Characters { get; }
        public Seq<string> Elements { get; }
        public string Font { get; }
        public double Cell { get; }
        public int Side => int.Max(1, (int)double.Ceiling(Cell));
        public int Columns => (int)double.Ceiling(double.Sqrt(Elements.Count));

        public static Fin<Glyphs> Validated(string characters, string font, double cell) {
            StringInfo text = new(characters);
            Seq<string> glyphs = toSeq(Enumerable.Range(0, text.LengthInTextElements).Select(element => text.SubstringByTextElements(element, 1)));
            return Fault.Unless(
                    !glyphs.IsEmpty && glyphs.Distinct().Count == glyphs.Count
                    && glyphs.ForAll(static glyph => char.GetUnicodeCategory(glyph, 0) is not (UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)),
                    ImagingReason.Range, characters)
                .Map(_ => new Glyphs(characters, glyphs, font, cell));
        }
    }

    public sealed record Noise(NoiseSource Source, Matrix3x2 Frame, double Time, HashSeed Seed) : ProceduralField;

    public sealed record STMap(CoordinateMap Map, PixelExtent Source) : ProceduralField;

    public sealed record NoiseLayer(
        NoiseSource Source, NoiseBasis WarpBasis, float Warp, double Time, Matrix3x2 Frame, HashSeed Seed, ColorRamp Colors, Option<ColorRamp> Glow, ColorEncoding Encoding,
        Option<VortexField> Vortex, Option<FieldEnvelope> Envelope, Option<float> Extinction) : ProceduralField;
}
