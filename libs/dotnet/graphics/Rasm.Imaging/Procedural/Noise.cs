using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
public readonly record struct HashSeed(int Seed, uint Period, uint Stream);

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Octaves {
    private const float MostDetail = 15f;

    public float Detail { get; }
    public float Roughness { get; }
    public float Lacunarity { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float detail, ref float roughness, ref float lacunarity) =>
        validationError = float.IsFinite(detail) && detail <= MostDetail && roughness >= 0f && float.IsFinite(roughness) && lacunarity >= 0f && float.IsFinite(lacunarity)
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
public sealed partial class WaveForm {
    public static readonly WaveForm Bands = new("bands");
    public static readonly WaveForm Rings = new("rings");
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
        bool spaced = randomness is not -1f && octaves is not { Lacunarity: 0f, Detail: > 0f, Roughness: > 0f };
        bool averaged = spaced && octaves.Detail > -1f && exponent > 0f;
        validationError = float.IsFinite(randomness) && smoothness >= 0f && float.IsFinite(smoothness) && !float.IsNaN(exponent) && feature.Map(f1: averaged, f2: averaged, distanceToEdge: spaced, nSphereRadius: true)
                ? null
                : Fault.Of(ImagingReason.Degenerate, (feature, octaves, exponent, randomness, smoothness));
    }
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(Perlin), nameof(Perlin))]
[JsonDerivedType(typeof(Voronoi), nameof(Voronoi))]
[JsonDerivedType(typeof(Gabor), nameof(Gabor))]
[JsonDerivedType(typeof(Magic), nameof(Magic))]
[JsonDerivedType(typeof(Wave), nameof(Wave))]
[JsonDerivedType(typeof(White), nameof(White))]
public abstract partial record NoiseBasis {
    public sealed record Perlin(NoiseDimensions Dimensions, Octaves Octaves, float Distortion, Fractal Fractal, float Offset, float Gain) : NoiseBasis {
        public static Perlin Default { get; } = new(NoiseDimensions.Three, Octaves.Create(2f, 0.5f, 2f), 0f, Fractal.Fbm, 0f, 1f);
        public static Perlin Plain { get; } = Default with { Octaves = Octaves.Create(0f, Default.Octaves.Roughness, Default.Octaves.Lacunarity) };
    }

    public sealed record Voronoi(VoronoiNoise Noise) : NoiseBasis {
        public static Voronoi Default { get; } = new(VoronoiNoise.Create(NoiseDimensions.Three, Perlin.Default.Octaves, VoronoiFeature.F1, 2f, 1f, 0f));
    }

    public sealed record Gabor(NoiseDimensions Dimensions, float Frequency, float Anisotropy, Angle Orientation) : NoiseBasis;

    public sealed record Magic(MagicNoise Noise) : NoiseBasis;

    public sealed record Wave(NoiseDimensions Dimensions, Octaves Octaves, float Distortion, WaveForm Form, WaveProfile Profile, Angle Phase, float DetailScale) : NoiseBasis {
        public static Wave Default { get; } = new(NoiseDimensions.Three, Perlin.Default.Octaves, 0f, WaveForm.Bands, WaveProfile.Sine, Angle.Zero, 1f);
    }

    public sealed record White(NoiseDimensions Dimensions) : NoiseBasis {
        public static White Default { get; } = new(NoiseDimensions.Three);
    }
}

public sealed record NoiseSource(NoiseBasis Basis, ShortSideLength ScaleX, ShortSideLength ScaleY, float DriftX, float DriftY, float Evolution) {
    public static NoiseSource Default { get; } = new(NoiseBasis.Perlin.Default, ShortSideLength.Create(1f), ShortSideLength.Create(1f), 0f, 0f, 0f);
}

[Union(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ProceduralField {
    public sealed record Normals(HashSeed Seed, Option<int> Lines) : ProceduralField;

    public sealed record Tiled(PixelPass Tile, Matrix3x2 Frame, Option<HashSeed> Seed) : ProceduralField;

    public sealed record Spectral(double Exponent, double Scale, double Density, HashSeed Seed) : ProceduralField;

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record Spread(PointSpread Function) : ProceduralField;

    public sealed record Surface(GlassSurface Glass, float Scale, float Held, HashSeed Seed) : ProceduralField;

    public sealed record Glyphs : ProceduralField {
        private Glyphs(string characters, Seq<string> elements, GlyphFont font, double cell) => (Characters, Elements, Font, Cell) = (characters, elements, font, cell);

        public string Characters { get; }
        public Seq<string> Elements { get; }
        public GlyphFont Font { get; }
        public double Cell { get; }
        public int Side => int.Max(1, (int)double.Ceiling(Cell));
        public int Columns => (int)double.Ceiling(double.Sqrt(Elements.Count));

        public static Fin<Glyphs> Validated(string characters, GlyphFont font, double cell) {
            StringInfo text = new(characters);
            Seq<string> glyphs = toSeq(Enumerable.Range(0, text.LengthInTextElements).Select(element => text.SubstringByTextElements(element, 1)));
            return Fault.Unless(
                    !glyphs.IsEmpty && glyphs.Distinct().Count == glyphs.Count
                    && glyphs.ForAll(static glyph => char.GetUnicodeCategory(glyph, 0) is not (UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)),
                    ImagingReason.Range, characters)
                .Map(_ => new Glyphs(characters, glyphs, font, cell));
        }
    }

    public sealed record Noise(NoiseSource Source, Matrix3x2 Frame, float Time, HashSeed Seed) : ProceduralField;

    public sealed record STMap(CoordinateMap Map, PixelExtent Source) : ProceduralField;
}
