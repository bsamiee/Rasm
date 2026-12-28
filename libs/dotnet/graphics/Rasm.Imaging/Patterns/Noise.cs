using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.IO.Hashing;
using System.Numerics;
using System.Numerics.Tensors;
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
    [property: Description("Number of the draw. Held for a clip it keeps every place, and another number draws them again")] uint Draw,
    [property: Description("Use the draw serves, apart from every other use of one seed")] uint Stream) {
    public static uint Named(string stream) => XxHash32.HashToUInt32(Encoding.UTF8.GetBytes(stream));

    [Description("Same seed for something else within one stream. A scatter takes use 1 and its clusters use 2")]
    public HashSeed Use(uint use, uint draw = 0u) => new(Seed, draw, XxHash32.HashToUInt32(MemoryMarshal.AsBytes([Stream, use])));

    [Description("The three as one number, for a record that takes a plain seed")]
    public uint Hashed => XxHash32.HashToUInt32(MemoryMarshal.AsBytes([this]));

    public float Swing => 2f * Share - 1f;

    [Description("The three as a number from 0 to 1")]
    public float Share => (float)Hashed / uint.MaxValue;
}

// --- [NOISE]

[Description("Kind of a noise, with the settings it alone has")]
public closed record NoiseBasis;

public sealed partial record Perlin : NoiseBasis;

public sealed partial record Voronoi : NoiseBasis {
    [Description("Give the nearest cell a draw of its own in W")]
    public bool Draw { get; init; }
}

public sealed partial record Gabor : NoiseBasis;

public sealed partial record Magic : NoiseBasis;

public sealed partial record WaveNoise : NoiseBasis;

public sealed partial record Shard : NoiseBasis;

[Description("A level of its own in each cell")]
public sealed record White : NoiseBasis {
    public static White Default { get; } = new();
}

public sealed record NoiseSource(
    NoiseBasis Basis,
    [property: Description("Distance from one swell, cell or wave to the next across")] ShortSideLength ScaleX,
    [property: Description("That distance up and down. 0 runs the pattern on")] ShortSideLength ScaleY) {
    public static NoiseSource Default { get; } = new(Perlin.Default, ShortSideLength.Create(1f), ShortSideLength.Create(1f));

    [Description("That distance in depth. 0 runs the pattern on")] public ShortSideLength ScaleZ { get; init; } = ShortSideLength.Create(0f);

    [Description("Finer copies of the noise that are added to it. Gabor, magic and white noise take none")]
    public Octaves Octaves { get; init; } = Octaves.Default;

    [Description("How far another noise pulls it out of place, as a standard deviation in its own scale. Magic noise bends each of its turns by it instead")]
    [Range(0f, float.MaxValue), Usual(0d, 1d)] public float Distortion { get; init; }

    [Description("Times that pull is bent by itself. 0 and 1 bend it once")]
    [Range(0, (int)shading_noise_limit.stages)] public int Stages { get; init; }

    [Description("Short sides it travels to the right each second"), Usual(-1d, 1d)] public float DriftX { get; init; }
    [Description("Short sides it travels up each second"), Usual(-1d, 1d)] public float DriftY { get; init; }

    [Description("Times a second it turns into another pattern, 0 to keep one")]
    [Range(0f, float.MaxValue), Usual(0d, 4d)] public float Evolution { get; init; }

    [Description("Time until the pattern repeats, zero for a noise that runs on")]
    public NodaTime.Duration Period { get; init; }

    [Description("Another draw of the same pattern")] public int Seed { get; init; }

    [Description("How far from one half a level of one standard deviation lies in a share, 0 for a kind that answers from 0 to 1 itself")]
    public float Swing {
        get {
            float detail = float.Min(Octaves.Roughness is 0f ? 0f : Octaves.Detail, (float)(Basis is Shard ? shading_octaves_limit.cells : shading_octaves_limit.count) - 1f);
            float[] heights = [.. toSeq(Range(0, (int)float.Ceiling(detail) + 1)).Map(octave => float.Pow(Octaves.Roughness, octave) * float.Min(1f, detail - octave + 1f))];
            return 0.14f * Basis switch {
                Perlin or Shard => TensorPrimitives.Norm(heights) / TensorPrimitives.Sum(heights),
                Gabor => 1f,
                Voronoi or Magic or WaveNoise or White => 0f,
            };
        }
    }

    internal bool Animated => this is not { DriftX: 0f, DriftY: 0f, Evolution: 0f };

    [Description("The noise at another width, its height in proportion")]
    public Fin<NoiseSource> Rescaled(ShortSideLength width)
        => ((float)ScaleX switch {
            > 0f and var held => ShortSideLength.Validated((float)((double)(float)width * (float)ScaleY / held)),
            _ => ScaleY,
        }).Map(height => this with { ScaleX = width, ScaleY = height });

    // --- [RECORDS]

    [Description("The noise a native record states")]
    public static Fin<NoiseSource> Of(field_noise stated)
        => from across in ShortSideLength.Validated(stated.wavelength.X)
           from down in ShortSideLength.Validated(stated.wavelength.Y)
           from depth in ShortSideLength.Validated(stated.wavelength.Z)
           select new NoiseSource(
            stated.basis switch {
                shading_noise_basis.voronoi => new Voronoi {
                    Draw = stated.drawn != 0u,
                    Feature = (VoronoiFeature)stated.voronoi.feature, Exponent = stated.voronoi.exponent, Randomness = stated.voronoi.randomness, Smoothness = stated.voronoi.smoothness,
                    Sizes = stated.voronoi.sizes, Wall = stated.voronoi.wall, WallSpread = stated.voronoi.wall_spread, Corner = stated.voronoi.corner,
                },
                shading_noise_basis.gabor => new Gabor { Frequency = stated.gabor.frequency, Anisotropy = stated.gabor.anisotropy, Orientation = Angle.FromRadians(stated.gabor.orientation) },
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
               Distortion = stated.distortion, Stages = (int)stated.stages, DriftX = stated.drift.X, DriftY = stated.drift.Y, Evolution = stated.evolution, Seed = unchecked((int)stated.seed),
           };

    [Description("The noise as a native record states it, its lengths as the reader counts them and its motion by the time of the reader")]
    public field_noise Parameters() {
        field_noise shared = new() {
            period = (float)Period.TotalSeconds,
            wavelength = new Vector3(ScaleX, ScaleY, ScaleZ), drift = new Vector3(DriftX, DriftY, 0f), evolution = Evolution, seed = unchecked((uint)Seed), distortion = Distortion, stages = (uint)Stages, impulses = 8u,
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

    [Description("The noise as a field, its scales counted in a width and drawn by a seed of the caller beside its own")]
    public field_noise Field(float width, HashSeed seed) {
        field_noise noise = Parameters();
        return noise with { wavelength = width * noise.wavelength, drift = width * noise.drift, seed = (seed with { Seed = unchecked(seed.Seed + Seed) }).Hashed };
    }

    [Description("The noise at a place of a picture. X is its level, in standard deviations about 0 for Perlin, shard and Gabor noise and from 0 to 1 for the others")]
    public Field Drawn(HashSeed seed, FieldPlacement placement, PixelExtent extent) {
        field_noise noise = Field(1f, seed) with { place = placement.Laid(extent) };
        Vector3 drift = noise.drift * new Vector3(1f, -1f, 1f);
        return noise.period > 0f && drift != Vector3.Zero ? Returning() : Patterns.Field.Of(noise with { drift = drift });

        Field Returning() {
            Vector2 way = Vector2.Transform(new Vector2(drift.X, drift.Y), Matrix3x2.CreateRotation(noise.place.turn.X));
            Field travel = Patterns.Field.Of(new field_time { pace = 1f, period = noise.period }).Through(at => (float)Travel(at, noise.period), noise.period);
            return Patterns.Field.Of(noise with { drift = Vector3.Zero })
                .Following(static (ref field_noise held) => ref held.place.origin.X, travel * way.X + noise.place.origin.X)
                .Following(static (ref field_noise held) => ref held.place.origin.Y, travel * way.Y + noise.place.origin.Y);
        }
    }

    private static double Travel(double seconds, double period) => double.SinPi(2d * (seconds % period) / period) * period / double.Tau;

    [Description("The level of that noise from 0 to 1 about one half")]
    public Field Share(HashSeed seed, FieldPlacement placement, PixelExtent extent) {
        Field level = Drawn(seed, placement, extent);
        return Swing is > 0f and var swing ? level.Through((-0.5f / swing, 0f), (0.5f / swing, 1f)) : level;
    }

    [Description("The noise moved to a moment. A loop leaves its evolution to the clock of the drawing and returns the drift to its start")]
    public field_noise At(double seconds, HashSeed seed) {
        field_noise noise = Field(1f, seed);
        double travel = noise.period > 0f ? Travel(seconds, noise.period) : seconds;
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
            place = new field_placement { origin = new Vector3((float)(DriftX * travel), (float)(DriftY * travel), noise.period > 0f ? 0f : (float)(-turns * depth)) },
        };
    }
}

[Description("Patches of every size up to their reach, which share an area as soil, wear and thin cover do. Lengths count in short sides of the picture")]
public sealed record Patches(
    [property: Description("Distance across the largest patches")] float Reach,
    [property: Description("Share of the area they cover")] float Share) {
    [Description("Distance across the smallest specks")] public float Finest { get; init; } = 0.0005f;
    [Description("Power of frequency by which their energy falls. 2 gives every size an equal part, more leaves smoother borders")] public float Exponent { get; init; } = 2f;
    [Description("0 for patches as dense at their border as inside, 1 for patches that begin at nothing")] public float Rise { get; init; } = 1f;
    [Description("Length of a patch over its width")] public float Stretch { get; init; } = 1f;

    [Description("How far a place lies within a patch, from 0 outside to 1")]
    public Field Drawn(HashSeed seed) {
        const float Crest = 3.5f;
        return this is not { Reach: > 0f, Share: > 0f } ? 0f : Raised((float)Normal.InvCDF(0d, 1d, double.Min(Share, double.BitDecrement(1d))));

        Field Raised(float lift) {
            Field noise = Field.Of(new field_noise {
                wavelength = new Vector3(Reach * float.Max(Stretch, 1f), Reach, 0f), basis = shading_noise_basis.perlin, seed = seed.Hashed,
                octaves = new shading_octaves {
                    detail = float.Clamp(float.Log2(Reach / Finest), 0f, (float)shading_octaves_limit.count - 1f), roughness = float.Exp2(1f - Exponent / 2f), lacunarity = 2f,
                },
            });
            Field even = Field.Above(noise.Y, 1f - Share);
            Field height = (Field.Max(noise, -lift) + lift) / (Crest + float.Max(lift, 0.5f - Crest));
            return Rise switch {
                <= 0f => even,
                >= 1f => height,
                var rise => Field.Lerp(even, height, rise),
            };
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
