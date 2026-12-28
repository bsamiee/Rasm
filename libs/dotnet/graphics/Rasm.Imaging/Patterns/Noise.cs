using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct HashSeed(
    int Seed,
    [property: Description("Number of the draw. Held for a clip it keeps every place, and another number draws them again")] uint Draw,
    [property: Description("Use the draw serves, apart from every other use of one seed")] uint Stream) {
    public static uint Named(string stream) => XxHash32.HashToUInt32(Encoding.UTF8.GetBytes(stream));

    [Description("Same seed for something else within one stream. A scatter takes use 1 and its clusters use 2")]
    public HashSeed Use(uint use, uint draw = 0u) => new(Seed, draw, XxHash32.HashToUInt32(MemoryMarshal.AsBytes([Stream, use])));

    public float Swing => 2f * XxHash32.HashToUInt32(MemoryMarshal.AsBytes([this])) / uint.MaxValue - 1f;
}

public readonly record struct OctaveSlope(
    [property: Description("How far steep ground below flattens an octave, which leaves ridges crisp and valleys smooth")] float Damping,
    [property: Description("How far an octave slides along the slope below it")] float Advection,
    [property: Description("Turn of an octave against the one below it")] Angle Turn);

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Octaves {
    public static Octaves Default { get; } = Create(2f, 0.5f, 2f, default);

    [Description("The octaves a native record states")]
    public static Octaves Of(metal_octaves_parameters stated)
        => Create(stated.detail, stated.roughness, stated.lacunarity, new OctaveSlope(stated.damping, stated.advection, Angle.FromRadians(stated.turn)));

    public float Detail { get; }
    public float Roughness { get; }
    public float Lacunarity { get; }
    public OctaveSlope Slope { get; }

    internal int Count => Roughness is 0f ? 1 : (int)float.Ceiling(Detail) + 1;

    internal Seq<(double Weight, double Amplitude)> Spectrum
        => toSeq(Range(0, Count)).Map(octave => (double.Min(1d, Detail - octave + 1d), double.Pow(Roughness, octave)));

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float detail, ref float roughness, ref float lacunarity, ref OctaveSlope slope)
        => validationError = detail is >= 0f and <= 15f && roughness is >= 0f and <= 1f && lacunarity is > 0f and <= 1000f
            && slope.Damping is >= 0f and <= 100f && slope.Advection is >= -10f and <= 10f && double.Abs(slope.Turn.Radians.ToDouble()) <= double.Tau
            && (roughness is 0f || float.IsFinite(float.Pow(lacunarity, float.Ceiling(detail))))
            ? null
            : Fault.Of(ImagingReason.Range, (detail, roughness, lacunarity, slope));
}

[SmartEnum<int>]
public sealed partial class NoiseDimensions {
    public static readonly NoiseDimensions One = new(1, ShadingTypes.metal_noise_peak_one);
    public static readonly NoiseDimensions Two = new(2, ShadingTypes.metal_noise_peak_two);
    public static readonly NoiseDimensions Three = new(3, ShadingTypes.metal_noise_peak_three);
    public static readonly NoiseDimensions Four = new(4, ShadingTypes.metal_noise_peak_four);

    internal double Peak { get; }
}

[SmartEnum<string>]
public sealed partial class Fractal {
    public static readonly Fractal Fbm = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Fbm)), metal_fractal_code.fbm, static (_, peak, _) => peak);
    public static readonly Fractal Multifractal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Multifractal)), metal_fractal_code.multifractal,
        static (folds, _, reach) => folds.Fold(1d, (product, fold) => product * (1d + fold.Weight * fold.Amplitude * reach)));
    public static readonly Fractal HeteroTerrain = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(HeteroTerrain)), metal_fractal_code.hetero_terrain,
        static (folds, peak, reach) => reach * Multifractal.Bound(folds.Tail, peak, reach));
    public static readonly Fractal HybridMultifractal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(HybridMultifractal)), metal_fractal_code.hybrid_multifractal,
        static (folds, _, reach) => folds.Sum(static fold => fold.Weight * fold.Amplitude) * reach);
    public static readonly Fractal RidgedMultifractal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(RidgedMultifractal)), metal_fractal_code.ridged_multifractal,
        static (folds, _, reach) => folds.Filter(static fold => fold.Weight >= 1d).Sum(static fold => fold.Amplitude) * reach * reach);

    public metal_fractal_code Code { get; }

    [UseDelegateFromConstructor]
    internal partial double Bound(Seq<(double Weight, double Amplitude)> folds, double peak, double reach);
}

[SmartEnum<string>]
public sealed partial class VoronoiFeature {
    public static readonly VoronoiFeature F1 = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(F1)), metal_voronoi_feature_code.f1);
    public static readonly VoronoiFeature F2 = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(F2)), metal_voronoi_feature_code.f2);
    public static readonly VoronoiFeature DistanceToEdge = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(DistanceToEdge)), metal_voronoi_feature_code.distance_to_edge);
    public static readonly VoronoiFeature NSphereRadius = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(NSphereRadius)), metal_voronoi_feature_code.n_sphere_radius);

    public metal_voronoi_feature_code Code { get; }
}

[SmartEnum<string>]
public sealed partial class WaveProfile {
    public static readonly WaveProfile Sine = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Sine)), metal_wave_profile_code.sine);
    public static readonly WaveProfile Saw = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Saw)), metal_wave_profile_code.saw);
    public static readonly WaveProfile Triangle = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Triangle)), metal_wave_profile_code.triangle);
    public static readonly WaveProfile Square = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Square)), metal_wave_profile_code.square);

    public metal_wave_profile_code Code { get; }
}

[SmartEnum<string>]
public sealed partial class WaveType {
    public static readonly WaveType Bands = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Bands)), metal_wave_type_code.bands);
    public static readonly WaveType Rings = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Rings)), metal_wave_type_code.rings);

    public metal_wave_type_code Code { get; }
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class MagicNoise {
    public int Depth { get; }
    public float Distortion { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int depth, ref float distortion)
        => validationError = depth is >= 0 and <= 10 && float.IsFinite(distortion) ? null : Fault.Of(ImagingReason.Range, (depth, distortion));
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

    public double NearestSiteReach {
        get {
            int rank = Dimensions.Key;
            double exponent = Feature.Map(f1: Exponent, f2: Exponent, distanceToEdge: 2f, nSphereRadius: 2f);
            double axis = 0.5d * (1d + Randomness);
            return Randomness is 0f ? 0.5d : double.Min(axis * double.Pow(rank, 1d / exponent),
                rank > 1 && exponent < 1d ? axis * rank + 2d : double.PositiveInfinity);
        }
    }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref VoronoiFeature feature, ref float exponent, ref float randomness, ref float smoothness) {
        bool scaled = float.IsNormal(float.Pow(octaves.Lacunarity, octaves.Count - 1));
        bool averaged = scaled && exponent > 0f && float.IsNormal(exponent);
        validationError = randomness is >= 0f and <= 1f && smoothness is >= 0f and <= float.MaxValue && float.IsFinite(exponent)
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

    public Fin<PerlinNoise> WithRoughness(float roughness)
        => Octaves.TryCreate(Octaves.Detail, roughness, Octaves.Lacunarity, Octaves.Slope, out Octaves? octaves, out Fault<ImagingReason>? error)
            && TryCreate(Dimensions, octaves, Distortion, Fractal, Offset, Gain, out PerlinNoise? changed, out error) ? changed : error;

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref float distortion, ref Fractal fractal, ref float offset, ref float gain)
        => validationError = float.IsFinite(offset) && float.IsFinite(gain) && double.Abs(distortion) * dimensions.Peak <= float.MaxValue
            && fractal.Bound(octaves.Spectrum, dimensions.Peak, dimensions.Peak + double.Abs(offset)) <= float.MaxValue
                ? null
                : Fault.Of(ImagingReason.Range, (dimensions, octaves, distortion, fractal, offset, gain));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class GaborNoise {
    public NoiseDimensions Dimensions { get; }
    public float Frequency { get; }
    public float Anisotropy { get; }
    public Angle Orientation { get; }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref float frequency, ref float anisotropy, ref Angle orientation)
        => validationError = frequency is >= 0f and <= float.MaxValue && anisotropy is >= 0f and <= 1f && double.IsFinite(orientation.Radians)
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
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref float distortion, ref WaveType waveType, ref WaveProfile profile,
        ref Angle phase, ref float detailScale)
        => validationError = distortion is >= -1000f and <= 1000f && detailScale is >= -1000f and <= 1000f && phase.Radians.ToDouble() is >= -1000d and <= 1000d
            ? null
            : Fault.Of(ImagingReason.Range, (distortion, phase, detailScale));
}

[ComplexValueObject]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ShardNoise {
    public NoiseDimensions Dimensions { get; }
    public Octaves Octaves { get; }
    public float Distortion { get; }
    public float Sharpness { get; }
    public int Count { get; }

    static partial void ValidateFactoryArguments(
        ref Fault<ImagingReason>? validationError, ref NoiseDimensions dimensions, ref Octaves octaves, ref float distortion, ref float sharpness, ref int count)
        => validationError = float.IsFinite(distortion) && sharpness is >= 0.015625f and <= 1000f && count is >= 1 and <= (int)metal_noise_limit.shards
            ? null
            : Fault.Of(ImagingReason.Range, (dimensions, octaves, distortion, sharpness, count));
}

[JsonDerivedType(typeof(Perlin), nameof(Perlin))]
[JsonDerivedType(typeof(Voronoi), nameof(Voronoi))]
[JsonDerivedType(typeof(Gabor), nameof(Gabor))]
[JsonDerivedType(typeof(Magic), nameof(Magic))]
[JsonDerivedType(typeof(Wave), nameof(Wave))]
[JsonDerivedType(typeof(White), nameof(White))]
[JsonDerivedType(typeof(Shard), nameof(Shard))]
public closed record NoiseBasis {
    [Description("The basis a native record states")]
    public static NoiseBasis Of(metal_noise_source_parameters stated) {
        return stated.basis switch {
            metal_noise_basis_code.perlin => new Perlin(PerlinNoise.Create(
                Sized(), Folded(), stated.distortion, Fractal.Items.First(item => item.Code == stated.perlin.fractal), stated.perlin.offset, stated.perlin.gain)),
            metal_noise_basis_code.voronoi => new Voronoi(VoronoiNoise.Create(
                Sized(), Folded(), VoronoiFeature.Items.First(item => item.Code == stated.voronoi.feature), stated.voronoi.exponent, stated.voronoi.randomness, stated.voronoi.smoothness)),
            metal_noise_basis_code.gabor => new Gabor(GaborNoise.Create(Sized(), stated.gabor.frequency, stated.gabor.anisotropy, Angle.FromRadians(stated.gabor.orientation))),
            metal_noise_basis_code.magic => new Magic(MagicNoise.Create((int)stated.magic.depth, stated.distortion)),
            metal_noise_basis_code.wave => new Wave(WaveNoise.Create(
                Sized(), Folded(), stated.distortion, WaveType.Items.First(item => item.Code == stated.wave.type), WaveProfile.Items.First(item => item.Code == stated.wave.profile),
                Angle.FromRadians(stated.wave.phase), stated.wave.detail_scale)),
            metal_noise_basis_code.shard => new Shard(ShardNoise.Create(Sized(), Folded(), stated.distortion, stated.shard.sharpness, (int)stated.shard.count)),
            _ => new White(Sized()),
        };

        NoiseDimensions Sized() => NoiseDimensions.Get(stated.dimensions);

        Octaves Folded() => Octaves.Of(stated.octaves);
    }

    public sealed record Perlin(PerlinNoise Noise) : NoiseBasis {
        public static Perlin Default { get; } = Fbm(Octaves.Default).ThrowIfFail();
        public static Perlin Plain { get; } = Fbm(Octaves.Create(0f, Default.Noise.Octaves.Roughness, Default.Noise.Octaves.Lacunarity, default)).ThrowIfFail();

        public static Fin<Perlin> Fbm(Octaves octaves, float distortion = 0f, Option<NoiseDimensions> dimensions = default)
            => PerlinNoise.TryCreate(dimensions.IfNone(NoiseDimensions.Three), octaves, distortion, Fractal.Fbm, 0f, 1f, out PerlinNoise? noise, out Fault<ImagingReason>? error)
                ? new Perlin(noise) : error;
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

    public sealed record Shard(ShardNoise Noise) : NoiseBasis;
}

public sealed record VortexField(int Arms, Angle Twist, ShortSideLength Radius, float Tunnel, float Spin) {
    public static VortexField Default { get; } = new(1, Angle.FromRadians(2.8d), ShortSideLength.Create(0.5f), 0.6f, 1f / float.Tau);

    public float Turns(double time) {
        double phase = double.FusedMultiplyAdd(Spin, time, -double.Truncate(Spin * time));
        return (float)(phase - double.Floor(phase));
    }
}

public sealed record FieldEnvelope(ShortSideLength Width, ShortSideLength Height) {
    public static FieldEnvelope Default { get; } = new(ShortSideLength.Create(1f), ShortSideLength.Create(1f));
}

public sealed record FlameShape(
    [property: Description("Width of the fuel at the root")] ShortSideLength Width,
    [property: Description("Height at which still air has burned it")] ShortSideLength Height) {
    public static FlameShape Default { get; } = new(ShortSideLength.Create(0.36f), ShortSideLength.Create(0.72f));

    [Description("Share of the height over which the flame rounds in under itself")] public Fraction Root { get; init; } = Fraction.Clamped(0.18f);
    [Description("Width of a fold")] public ShortSideLength Fold { get; init; } = ShortSideLength.Create(0.12f);
    [Description("Height of a fold over its width")] public float Stretch { get; init; } = 2.2f;
    [Description("Folds within folds")] public Octaves Folds { get; init; } = Octaves.Create(2f, 0.45f, 2.1f, default);
    [Description("Swing of the fuel around its mean, with zero for a still flame")] public float Turbulence { get; init; } = 1.2f;
    [Description("Widths the tip is carried to the side")] public float Sway { get; init; } = 0.6f;
    [Description("Share of the fuel burning at once, which sets the thickness of the glowing sheet")] public Fraction Sheet { get; init; } = Fraction.Clamped(0.11f);
    [Description("Optical depth of a radius filled with soot")] public float Soot { get; init; } = 1.6f;
    [Description("Heat the gas loses on its way to the tip")] public Fraction Cooling { get; init; } = Fraction.Clamped(0.3f);
    public int Slices { get; init; } = 6;

    internal bool IsValid
        => Width > 0f && Height > 0f && Fold > 0f && (float)Sheet > 0f && Slices > 0 && Stretch is > 0f and < float.PositiveInfinity && Turbulence is >= 0f and < float.PositiveInfinity
            && Sway is >= 0f and < float.PositiveInfinity && Soot is >= 0f and < float.PositiveInfinity;
}

public sealed record EmberStyle {
    public static EmberStyle Default { get; } = new();

    [Description("Length of an ember along its way over its width")] public float Streak { get; init; } = 1.6f;
    [Description("Light spread around an ember over the light in it")] public Fraction Halo { get; init; } = Fraction.Clamped(0.14f);
    [Description("Radii over which it spreads")] public float HaloReach { get; init; } = 3f;
    [Description("Light a cold ember returns")] public Fraction Reflected { get; init; } = Fraction.Clamped(0.014f);

    internal bool IsValid => Streak is >= 1f and < float.PositiveInfinity && HaloReach is >= 1f and < float.PositiveInfinity;
}

public sealed record NoiseSource(NoiseBasis Basis, ShortSideLength ScaleX, ShortSideLength ScaleY, float DriftX, float DriftY, float Evolution) {
    public static NoiseSource Default { get; } = new(NoiseBasis.Perlin.Default, ShortSideLength.Create(1f), ShortSideLength.Create(1f), 0f, 0f, 0f);

    [Description("The noise a native record states")]
    public static NoiseSource Of(metal_noise_source_parameters stated)
        => new(NoiseBasis.Of(stated), ShortSideLength.Create(stated.scale_x), ShortSideLength.Create(stated.scale_y), stated.drift_x, stated.drift_y, stated.evolution) { Stages = (int)stated.stages };

    [Description("Times the distortion of the basis bends itself")] public int Stages { get; init; }

    internal bool Animated => this is not { DriftX: 0f, DriftY: 0f, Evolution: 0f };

    internal Fin<NoiseSource> Validated()
        => Fault.Unless(float.IsNormal(ScaleX) && float.IsNormal(ScaleY) && TensorPrimitives.IsFiniteAll([DriftX, DriftY, Evolution]) && Stages is >= 0 and <= (int)metal_noise_limit.stages, ImagingReason.Range, this).Map(_ => this);

    public Fin<NoiseSource> Rescaled(ShortSideLength width)
        => from current in Validated()
           let height = (float)((double)(float)width * (float)current.ScaleY / (float)current.ScaleX)
           from positive in Fault.Unless(float.IsNormal(width) && float.IsNormal(height), ImagingReason.Range, (width, height))
           from vertical in ShortSideLength.Validated(height)
           select current with { ScaleX = width, ScaleY = vertical };
}
