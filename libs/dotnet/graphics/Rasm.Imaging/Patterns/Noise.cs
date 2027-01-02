using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using MathNet.Numerics.Distributions;
using Rasm.Editing.Properties;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct HashSeed(
    int Seed,
    uint Draw,
    uint Stream) {
    public uint Hashed => XxHash32.HashToUInt32(MemoryMarshal.AsBytes([this]));
    public float Swing => 2f * Share - 1f;
    public float Share => (float)Hashed / uint.MaxValue;

    public static uint Named(string stream) => XxHash32.HashToUInt32(Encoding.UTF8.GetBytes(stream));
    public HashSeed Use(uint use, uint draw = 0u) => new(Seed, draw, XxHash32.HashToUInt32(MemoryMarshal.AsBytes([Stream, use])));
}

public closed record NoiseBasis;
public sealed partial record Perlin : NoiseBasis;

public sealed partial record Voronoi : NoiseBasis {
    public bool Draw { get; init; }
}

public sealed partial record Gabor : NoiseBasis {
    [Range(1, ShadingTypes.shading_gabor_impulse_limit)] public int Impulses { get; init; } = ShadingTypes.shading_gabor_impulse_limit;
}

public sealed partial record Magic : NoiseBasis;
public sealed partial record WaveNoise : NoiseBasis;
public sealed partial record Shard : NoiseBasis;

public sealed record White : NoiseBasis {
    public static White Default { get; } = new();
}

public sealed record NoiseSource(
    NoiseBasis Basis,
    ShortSideLength ScaleX,
    ShortSideLength ScaleY) {
    public static NoiseSource Default { get; } = new(Perlin.Default, ShortSideLength.Create(1f), ShortSideLength.Create(1f));

    public ShortSideLength ScaleZ { get; init; } = ShortSideLength.Create(0f);
    public Octaves Octaves { get; init; } = Octaves.Default;

    [Range(0f, float.MaxValue)][Usual(0d, 1d)] public float Distortion { get; init; }

    [Range(0, (int)shading_noise_limit.stages)] public int Stages { get; init; }

    [Usual(-1d, 1d)] public float DriftX { get; init; }

    [Usual(-1d, 1d)] public float DriftY { get; init; }

    [Usual(-1d, 1d)] public float DriftZ { get; init; }

    [Range(0f, float.MaxValue)][Usual(0d, 4d)] public float Evolution { get; init; }

    public NodaTime.Duration Period { get; init; }
    public int Seed { get; init; }

    public float Swing {
        get {
            return 0.14f * Basis switch {
                Perlin => Deviation(shading_octaves_limit.count),
                Shard => Deviation(shading_octaves_limit.cells),
                Gabor => 1f,
                Voronoi or Magic or WaveNoise or White => 0f,
            };

            float Deviation(shading_octaves_limit limit) {
                double ratio = Octaves.Roughness;
                double detail = double.Min(Octaves.Detail, (double)limit - 1d);
                double count = double.Floor(detail) + 1d;
                double last = detail - (count - 1d);
                return (float)(double.Sqrt(Sum(ratio * ratio, last * last)) / Sum(ratio, last));

                double Sum(double step, double tail) {
                    double power = double.Pow(step, count);
                    return (step is 1d ? count : (1d - power) / (1d - step)) + tail * power;
                }
            }
        }
    }

    internal bool Animated => this is not { DriftX: 0f, DriftY: 0f, DriftZ: 0f, Evolution: 0f };

    public Fin<NoiseSource> Rescaled(ShortSideLength width)
        => ((float)ScaleX switch {
            > 0f and var held => ShortSideLength.Validated((float)((double)(float)width * (float)ScaleY / held)),
            _ => ScaleY,
        }).Map(height => this with { ScaleX = width, ScaleY = height });

    public static Fin<NoiseSource> Of(field_noise stated)
        => from across in ShortSideLength.Validated(stated.wavelength.X)
           from down in ShortSideLength.Validated(stated.wavelength.Y)
           from depth in ShortSideLength.Validated(stated.wavelength.Z)
           select new NoiseSource(
            stated.basis switch {
                shading_noise_basis.voronoi => new Voronoi {
                    Draw = stated.drawn is not 0u,
                    Feature = (VoronoiFeature)stated.voronoi.feature, Exponent = stated.voronoi.exponent, Randomness = stated.voronoi.randomness, Smoothness = stated.voronoi.smoothness,
                    Sizes = stated.voronoi.sizes, Wall = stated.voronoi.wall, WallSpread = stated.voronoi.wall_spread, Corner = stated.voronoi.corner,
                },
                shading_noise_basis.gabor => new Gabor {
                    Frequency = stated.gabor.frequency, Anisotropy = stated.gabor.anisotropy, Orientation = Angle.FromRadians(stated.gabor.orientation),
                    Impulses = stated.impulses is 0u ? Gabor.Default.Impulses : (int)stated.impulses,
                },
                shading_noise_basis.magic => new Magic { Depth = (int)stated.magic.depth },
                shading_noise_basis.wave => new WaveNoise {
                    Type = (WaveType)stated.wave.type, Profile = (WaveProfile)stated.wave.profile, Phase = Angle.FromRadians(stated.wave.phase), DetailScale = stated.wave.detail_scale,
                },
                shading_noise_basis.shard => new Shard { Sharpness = stated.shard.sharpness, Count = (int)stated.shard.count },
                shading_noise_basis.white => White.Default,
                _ => new Perlin { Fractal = (Fractal)stated.perlin.fractal, Offset = stated.perlin.offset, Gain = stated.perlin.gain },
            },
            across, down) {
               ScaleZ = depth,
               Period = NodaTime.Duration.FromSeconds(stated.period),
               Octaves = new Octaves {
                   Detail = stated.octaves.detail, Roughness = stated.octaves.roughness, Lacunarity = stated.octaves.lacunarity, Damping = stated.octaves.damping,
                   Advection = stated.octaves.advection, Turn = Angle.FromRadians(stated.octaves.turn),
               },
               Distortion = stated.distortion, Stages = (int)stated.stages, DriftX = stated.drift.X, DriftY = stated.drift.Y, DriftZ = stated.drift.Z, Evolution = stated.evolution, Seed = unchecked((int)stated.seed),
           };

    public field_noise Parameters() {
        field_noise shared = new() {
            period = (float)Period.TotalSeconds,
            wavelength = new Vector3(ScaleX, ScaleY, ScaleZ), drift = new Vector3(DriftX, DriftY, DriftZ), evolution = Evolution, seed = unchecked((uint)Seed), distortion = Distortion, stages = (uint)Stages,
            impulses = (uint)Gabor.Default.Impulses,
            octaves = new shading_octaves {
                detail = Octaves.Detail, roughness = Octaves.Roughness, lacunarity = Octaves.Lacunarity, damping = Octaves.Damping, advection = Octaves.Advection, turn = (float)Octaves.Turn.Radians,
            },
        };
        return Basis switch {
            Perlin held => shared with {
                basis = shading_noise_basis.perlin,
                perlin = new shading_perlin { fractal = (shading_fractal)held.Fractal, offset = held.Offset, gain = held.Gain },
            },
            Voronoi held => shared with {
                basis = shading_noise_basis.voronoi,
                drawn = held.Draw ? 1u : 0u,
                voronoi = new shading_voronoi {
                    feature = (shading_voronoi_feature)held.Feature, exponent = held.Exponent, randomness = held.Randomness, smoothness = held.Smoothness,
                    sizes = held.Sizes, wall = held.Wall, wall_spread = held.WallSpread, corner = held.Corner,
                },
            },
            Gabor held => shared with {
                basis = shading_noise_basis.gabor,
                impulses = (uint)held.Impulses,
                gabor = new shading_gabor { frequency = held.Frequency, anisotropy = held.Anisotropy, orientation = (float)held.Orientation.Radians },
            },
            Magic held => shared with { basis = shading_noise_basis.magic, magic = new shading_magic { depth = (uint)held.Depth } },
            WaveNoise held => shared with {
                basis = shading_noise_basis.wave,
                wave = new shading_wave_noise { type = (shading_wave_type)held.Type, profile = (shading_wave_profile)held.Profile, phase = (float)held.Phase.Radians, detail_scale = held.DetailScale },
            },
            Shard held => shared with { basis = shading_noise_basis.shard, shard = new shading_shard { sharpness = held.Sharpness, count = (uint)held.Count } },
            White => shared with { basis = shading_noise_basis.white },
        };
    }

    public field_noise Field(float width, HashSeed seed) {
        field_noise noise = Parameters();
        return noise with { wavelength = width * noise.wavelength, drift = width * noise.drift, seed = (seed with { Seed = unchecked(seed.Seed + Seed) }).Hashed };
    }

    public Field Drawn(HashSeed seed, FieldPlacement placement, PixelExtent extent) {
        field_noise noise = Field(1f, seed) with { place = placement.Laid(extent) };
        Vector3 drift = noise.drift * new Vector3(1f, -1f, 1f);
        return noise.period > 0f && drift != Vector3.Zero ? Returning() : Patterns.Field.Of(noise with { drift = drift });

        Field Returning() {
            Vector2 way = Vector2.Transform(new Vector2(drift.X, drift.Y), Matrix3x2.CreateRotation(noise.place.turn.X));
            Field travel = Patterns.Field.Of(new field_time { pace = 1f, period = noise.period }).Through(at => (float)Travel(at, noise.period), noise.period);
            return Patterns.Field.Of(noise with { drift = Vector3.Zero })
                .Following(static (ref held) => ref held.place.origin.X, travel * way.X + noise.place.origin.X)
                .Following(static (ref held) => ref held.place.origin.Y, travel * way.Y + noise.place.origin.Y)
                .Following(static (ref held) => ref held.place.origin.Z, travel * drift.Z + noise.place.origin.Z);
        }
    }

    public Field Share(HashSeed seed, FieldPlacement placement, PixelExtent extent) {
        Field level = Drawn(seed, placement, extent);
        return Swing is > 0f and var swing ? level.Through((-0.5f / swing, 0f), (0.5f / swing, 1f)) : level;
    }

    public field_noise At(double seconds, HashSeed seed) {
        field_noise noise = Field(1f, seed);
        double travel = noise.period > 0f ? Travel(seconds % noise.period / noise.period, noise.period) : seconds;
        double turns = Basis switch {
            WaveNoise => Evolution * seconds % 1d,
            Magic => Evolution * seconds % double.Tau,
            Perlin or Voronoi or Gabor or Shard or White => Evolution * seconds,
        };
        float depth = noise.period <= 0f && noise.wavelength is { Z: 0f } && Evolution > 0f ? noise.wavelength.X : noise.wavelength.Z;
        return noise with {
            wavelength = noise.wavelength with { Z = depth },
            drift = Vector3.Zero,
            evolution = noise.period > 0f ? Evolution : 0f,
            place = new field_placement { origin = new Vector3((float)(DriftX * travel), (float)(DriftY * travel), (float)(DriftZ * travel - (noise.period > 0f ? 0d : turns * depth))) },
        };
    }

    private static double Travel(double phase, double period) => double.SinPi(2d * phase) * period / double.Tau;
}

public sealed record Patches(
    float Reach,
    float Share) {
    public float Finest { get; init; } = 0.0005f;
    public float Exponent { get; init; } = 2f;
    public float Rise { get; init; } = 1f;
    public float Stretch { get; init; } = 1f;

    public Field Drawn(HashSeed seed) {
        return this is { Reach: > 0f, Share: > 0f } ? Raised(Field.Of(new field_noise {
            wavelength = new Vector3(Reach * float.Max(Stretch, 1f), Reach, 0f), basis = shading_noise_basis.perlin, seed = seed.Hashed,
            octaves = new shading_octaves {
                detail = float.Clamp(float.Log2(Reach / Finest), 0f, (float)shading_octaves_limit.count - 1f), roughness = float.Exp2(1f - Exponent / 2f), lacunarity = 2f,
            },
        })) : 0f;

        Field Raised(Field noise) => Rise switch {
            <= 0f => Coverage(noise),
            >= 1f => Height(noise),
            var rise => Field.Lerp(Coverage(noise), Height(noise), rise),
        };

        Field Coverage(Field noise) => Share >= 1f ? 1f : noise.Y.Through((1f - Share, 0f), (1f - Share, 1f));

        Field Height(Field noise) {
            const float Crest = 3.5f;
            float lift = (float)Normal.InvCDF(0d, 1d, double.Min(Share, double.BitDecrement(1d)));
            return (Field.Max(noise, -lift) + lift) / float.Max(0.5f, Crest + lift);
        }
    }
}

public sealed record VortexField(
    [property: Range(0, int.MaxValue)] int Arms, Angle Twist, [property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] ShortSideLength Radius, float Tunnel, float Spin) {
    public static VortexField Default { get; } = new(1, Angle.FromRadians(2.8d), ShortSideLength.Create(0.5f), 0.6f, 1f / float.Tau);

    public float Turns(double time) {
        double phase = double.FusedMultiplyAdd(Spin, time, -double.Truncate(Spin * time));
        return (float)(phase - double.Floor(phase));
    }
}

public sealed record FieldEnvelope(ShortSideLength Width, ShortSideLength Height) {
    public static FieldEnvelope Default { get; } = new(ShortSideLength.Create(1f), ShortSideLength.Create(1f));
}
