using System.Numerics;
using Darkroom.Chain;
using MathNet.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal;
using Rasm.Metal.Interop;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record VortexField(int Arms, Angle Twist, ShortSideLength Radius, float Tunnel, float Spin) {
    public static VortexField Default { get; } = new(1, Angle.FromRadians(2.8d), ShortSideLength.Create(0.5f), 0.6f, 1f / float.Tau);
}

internal sealed record FieldEnvelope(ShortSideLength Width, ShortSideLength Height) {
    public static FieldEnvelope Default { get; } = new(ShortSideLength.Create(1f), ShortSideLength.Create(1f));
}

internal sealed record NoiseTexture(
    NoiseSource Noise, FieldPlacement Placement, float Warp, NoiseBasis WarpBasis, Seq<RampStop> Colors, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<NoiseTexture> {
    private static readonly Octaves s_voronoiOctaves = Octaves.Create(1f, 0.5f, 2f);
    private static readonly Polynomial s_smoother = new(0d, 0d, 0d, 10d, -15d, 6d);

    public Option<VortexField> VortexShape { get; init; }
    public Option<FieldEnvelope> Envelope { get; init; }
    public Option<Blackbody> Incandescence { get; init; }
    public Option<float> Extinction { get; init; }

    public static NoiseTexture Default { get; } = new(
        NoiseSource.Default with { ScaleX = ShortSideLength.Create(1f / 5f), ScaleY = ShortSideLength.Create(1f / 5f) }, FieldPlacement.Default, 0f,
        new NoiseBasis.Wave(WaveNoise.Create(NoiseDimensions.Three, Octaves.Create(2f, 0.186957f, 2f), 14.9f, WaveType.Bands, WaveProfile.Sine, Angle.FromRadians(-3d), 1.3f)),
        Presets.Grayscale, GeneratedLayer.Default, 0, Timing.Default);

    public static NoiseTexture TurbulentNoise { get; } = Default with { Noise = Default.Noise with { Evolution = 0.3f } };

    public static NoiseTexture BlockNoise { get; } = Default with { Noise = Default.Noise with { Basis = NoiseBasis.White.Default } };

    public static NoiseTexture Diamonds { get; } = Default with {
        Noise = Default.Noise with { Basis = new NoiseBasis.Voronoi(Rasm.Imaging.Procedural.VoronoiNoise.Create(NoiseDimensions.Three, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.F2, 2f, 0f, 0f)) },
    };

    public static NoiseTexture VoronoiNoise { get; } = TurbulentNoise with {
        Noise = TurbulentNoise.Noise with { Basis = new NoiseBasis.Voronoi(Rasm.Imaging.Procedural.VoronoiNoise.Create(NoiseDimensions.Three, s_voronoiOctaves, VoronoiFeature.F1, 2f, 1f, 0f)) },
    };

    public static NoiseTexture Sparkle { get; } = VoronoiNoise with {
        Noise = VoronoiNoise.Noise with { Basis = new NoiseBasis.Voronoi(Rasm.Imaging.Procedural.VoronoiNoise.Create(NoiseDimensions.Three, s_voronoiOctaves, VoronoiFeature.F1, 1f, 1f, 1f)) },
    };

    public static NoiseTexture VoronoiCells { get; } = Default with {
        Noise = Default.Noise with {
            Basis = new NoiseBasis.Voronoi(Rasm.Imaging.Procedural.VoronoiNoise.Create(NoiseDimensions.Three, NoiseBasis.Perlin.Plain.Noise.Octaves, VoronoiFeature.DistanceToEdge, 2f, 1f, 0f)),
            DriftY = -0.6f,
        },
    };

    public static NoiseTexture Waves { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = NoiseBasis.Wave.Default.Noise switch {
                var wave => new NoiseBasis.Wave(WaveNoise.Create(wave.Dimensions, wave.Octaves, 4f, wave.WaveType, wave.Profile, wave.Phase, 2f)),
            },
            ScaleX = ShortSideLength.Create(float.Tau / 20f),
            ScaleY = ShortSideLength.Create(float.Tau / 20f),
            DriftX = -0.3f / 20f,
        },
    };

    public static NoiseTexture LightLeak { get; } = (Fade: (Low: 0.1f, High: 0.6f), Bias: (Low: 0.225f, High: 0.775f)) switch {
        var (fade, bias) => Default with {
            Noise = NoiseSource.Default with { Basis = NoiseBasis.Perlin.Plain, ScaleX = ShortSideLength.Create(1f / 0.7f), ScaleY = ShortSideLength.Create(1f / 0.7f), Evolution = 0.5f },
            Colors = Presets.Sampled(n => new Vector4(Vector3.Lerp(new(1f, 0.7529f, 0.6584f), new(0.0437f, 0.0116f, 1f), Presets.Map(n, bias)), 1f - Presets.Map(n, fade)), 0.1f, 0.225f, 0.6f),
            Layer = GeneratedLayer.Added,
        },
    };

    public static NoiseTexture Flow { get; } = (Cover: (Low: 0.37f, High: 0.87f), Tint: (Low: 0.62f, High: 1.1f)) switch {
        var (cover, tint) => Default with {
            Noise = NoiseSource.Default with { Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(2.48f, 0f, 12.4f), 7.25f, Fractal.Fbm, 0f, 1f)), Evolution = 0.15f },
            Warp = 0.0566f,
            Colors = Presets.Sampled(n => new Vector4(Vector3.Lerp(new(0.305f, 0.129f, 1f), new(1f, 0.059f, 0.298f), (float)s_smoother.Evaluate(Presets.Map(n, tint))), Presets.Map(n, cover)), 0.37f, 0.62f, 0.87f, 1f),
            Layer = GeneratedLayer.Added,
        },
    };

    public static NoiseTexture Vortex { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(4f, 0.2f, 3f), 0.5f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(1f / 6f),
            ScaleY = ShortSideLength.Create(1f / 6f),
            Evolution = 0.3f,
        },
        VortexShape = VortexField.Default,
        Colors = Presets.Sampled(static n => (n * ((0.8f * 2f * new Vector3(0.134f, 0.431f, 0.5f)) + new Vector3(0.2f))) switch { var tint => new Vector4(tint * tint * tint * tint, 1f) }, 0f, 0.5f, 1f),
    };

    public static NoiseTexture Fire { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(4f, 0.5f, 2f), 1f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.5f / 0.7f),
            ScaleY = ShortSideLength.Create(1f / 0.7f),
            DriftY = 5f,
        },
        Placement = FieldPlacement.Default with { Center = new(0.5f, 1f) },
        Colors = Presets.Threshold(Vector3.One, 0.17f, 1f),
        Envelope = FieldEnvelope.Default,
        Incandescence = Blackbody.Default,
        Layer = GeneratedLayer.Added,
    };

    public static NoiseTexture Smoke { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(5f, 0.55f, 2f), 0.5f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.2f * ReferenceFrame.GreaterSide),
            ScaleY = ShortSideLength.Create(1.5f * 0.2f * ReferenceFrame.GreaterSide),
            DriftY = 0.05f * ReferenceFrame.GreaterSide,
            Evolution = 0.3f,
        },
        Colors = Presets.Threshold(new Vector3(0.04f), 0.4f, 0.8f, eased: true),
        Extinction = 2f,
    };

    public static NoiseTexture Mist { get; } = Default with {
        Noise = NoiseSource.Default with {
            Basis = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.45f, 2f), 0f, Fractal.Fbm, 0f, 1f)),
            ScaleX = ShortSideLength.Create(0.5f * ReferenceFrame.GreaterSide),
            ScaleY = ShortSideLength.Create(0.5f * 0.5f * ReferenceFrame.GreaterSide),
            DriftX = 0.02f * ReferenceFrame.GreaterSide,
            Evolution = 0.1f,
        },
        Colors = Presets.Threshold(new Vector3(0.7f), 0.3f, 0.9f, eased: true),
        Extinction = 0.6f,
    };

    public static Seq<(string Name, Func<NoiseTexture, NoiseTexture> Look)> Looks { get; } = [
        (nameof(TurbulentNoise), static _ => TurbulentNoise), (nameof(BlockNoise), static _ => BlockNoise), (nameof(Diamonds), static _ => Diamonds),
        (nameof(VoronoiNoise), static _ => VoronoiNoise), (nameof(Sparkle), static _ => Sparkle), (nameof(VoronoiCells), static _ => VoronoiCells),
        (nameof(Waves), static _ => Waves), (nameof(LightLeak), static _ => LightLeak), (nameof(Flow), static _ => Flow),
        (nameof(Vortex), static _ => Vortex), (nameof(Smoke), static _ => Smoke), (nameof(Mist), static _ => Mist)];

    public static Fin<Option<PixelPass>> Pass(NoiseTexture state, PixelPass input, PassContext context) =>
        from colors in RampTables.Of(state.Colors, context.Working)
        let glow = state.Incandescence.Map(emission => emission.Glow(context.Working))
        from table in RampTables.Table([.. colors.Samples, .. glow.ToSeq().Bind(static ramp => toSeq(ramp.Samples))], context)
        let time = state.Timing.At(context).TotalSeconds
        from noise in state.Noise.Parameters(time)
        from warp in state.Warp is 0f ? default(rasm_metal_noise_source_parameters) : (state.Noise with { Basis = state.WarpBasis }).Parameters(time)
        let vortex = state.VortexShape.IfNone(VortexField.Default)
        let turns = vortex.Spin * time
        let phase = (turns % 1d) + (double.FusedMultiplyAdd(vortex.Spin, time, -turns) % 1d)
        let envelope = state.Envelope.IfNone(FieldEnvelope.Default)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<Noise_layer>(new Noise_layer {
                noise = noise,
                warp_basis = warp,
                frame = state.Placement.Frame(context.Extent),
                seed = NoiseStream.NoiseTexture.Seed(state.Seed).Parameters,
                colors = (uint)colors.Samples.Length,
                warp = state.Warp,
                has_vortex_shape = state.VortexShape.IsSome.Flag,
                arms = vortex.Arms,
                twist = (float)vortex.Twist.Radians,
                radius = vortex.Radius,
                tunnel = vortex.Tunnel,
                turns = (float)(phase - double.Floor(phase)),
                has_envelope = state.Envelope.IsSome.Flag,
                envelope = new Vector2(envelope.Width, envelope.Height),
                has_extinction = state.Extinction.IsSome.Flag,
                extinction = state.Extinction.IfNone(0f),
            }),
            [table], context.Extent)));
}
