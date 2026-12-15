using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ParticleField(
    PointCells Cells, int Layers, Angle Heading, float Speed, NoiseBasis Basis, ShortSideLength Eddy, float Evolution, float Depth, float DepthVariation, float Focus, Iris Aperture,
    float Fringe, NodaTime.Duration Shutter, float Fade, bool Covering, Seq<RampStop> Coating, Seq<RampStop> Colors, Blackbody Emission, float Incandescence,
    float Twinkle, float TwinkleRate, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<ParticleField> {
    public Option<ShortSideLength> Turbulence { get; init; }
    public Option<ShortSideLength> Defocus { get; init; }
    public Option<float> Radiance { get; init; }

    public static ParticleField Default { get; } = new(
        new(ShortSideLength.Create(ReferenceFrame.GreaterSide / 2f / 10f), 1f, 2f * 0.2f, 0.5f, 1f, 1f / 1.8f), 4, Angle.FromRadians(double.Atan2(0.5d, 0.4d)),
        24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * (ReferenceFrame.GreaterSide / 2f), NoiseBasis.Perlin.Default, ShortSideLength.Create(ReferenceFrame.GreaterSide / 2f / 1.6f),
        1.6f * (24f * 0.05f * 0.5f) / 3200f, 4f, 1f, 1f, Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d), 0f, NodaTime.Duration.FromSeconds(0.5d / 24d), 0f, Covering: false, Presets.White,
        Presets.White, Blackbody.Default, 0f, 0f, 0f, GeneratedLayer.Added with { Exposure = 2f }, 0, Timing.Default) {
        Turbulence = ShortSideLength.Create(0.12f / 2f * (ReferenceFrame.GreaterSide / 2f)),
        Defocus = ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide),
        Radiance = 0f,
    };

    public static ParticleField Rain { get; } = Default with {
        Cells = new(ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide), 0.5f, 2f * 0.2f, 0.5f, 1f, 0.5f),
        Heading = Angle.FromDegrees(-90),
        Speed = 2.5f * ReferenceFrame.GreaterSide,
        Turbulence = None,
        Aperture = Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d),
        Layer = GeneratedLayer.Default,
        Covering = true,
        Radiance = None,
    };

    public static ParticleField Snow { get; } = Rain with {
        Cells = new(ShortSideLength.Create(0.03f * ReferenceFrame.GreaterSide), 0.5f, 2f * 0.3f, 0.6f, 1.3f, 0.6f),
        Speed = 0.3f * ReferenceFrame.GreaterSide,
        Turbulence = ShortSideLength.Create(0.02f / 2f * ReferenceFrame.GreaterSide),
        Colors = Presets.Solid(new Vector3(0.8f)),
        Coating = Presets.Solid(new Vector3(0.8f)),
    };

    public static ParticleField Sparks { get; } = Default with {
        Cells = Default.Cells with { Density = 0.3f, Size = 2f * 0.1f, Variation = 0.8f, Spread = 2.3f, Softness = 0.3f },
        Heading = Angle.FromDegrees(90),
        Speed = 0.4f * ReferenceFrame.GreaterSide,
        Turbulence = ShortSideLength.Create(0.03f / 2f * ReferenceFrame.GreaterSide),
        Emission = Blackbody.Default with { Cool = 1000d },
        Incandescence = 1f,
    };

    public static ParticleField CellRain { get; } = Default with {
        Covering = true,
        Radiance = None,
        Cells = Default.Cells with { Variation = 0f, Spread = 0f, Softness = 0f },
        Heading = Angle.FromDegrees(-90),
        Defocus = None,
        Aperture = Iris.Create(4, double.Pi / 4d, 0d, 0d, 1d),
    };

    public static ParticleField Starfield { get; } = Rain with {
        Cells = new(ShortSideLength.Create(0.005f * ReferenceFrame.GreaterSide), 0.12f, 2f * 0.1f, 0.5f, 4f, 1f),
        Layers = 1,
        Depth = 1f,
        Speed = 0f,
        Defocus = None,
        Emission = new(3000d, 12_000d),
        Incandescence = 1f,
        Layer = GeneratedLayer.Added,
        Covering = false,
        Radiance = 0f,
    };

    public static Seq<(string Name, Func<ParticleField, ParticleField> Look)> Looks { get; } = [
        (nameof(Rain), static _ => Rain), (nameof(Snow), static _ => Snow), (nameof(Sparks), static _ => Sparks), (nameof(CellRain), static _ => CellRain), (nameof(Starfield), static _ => Starfield)];

    public static Fin<Option<PixelPass>> Pass(ParticleField state, PixelPass input, PassContext context)
        => state.Cells.IsEmpty || state.Layers < 1 || state.Aperture.Obstruction is 1d || (!state.Covering && state.Radiance.IsNone) ? Option<PixelPass>.None
            : from colors in RampTables.Of(state.Colors, context.Working)
              from coating in RampTables.Of(state.Coating, context.Working)
              select Some(state.Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Particles(
                  state.Cells, state.Layers, state.Heading, state.Speed, state.Basis, state.Eddy, state.Evolution, state.Depth, state.DepthVariation, state.Focus, state.Aperture, state.Fringe,
                  state.Shutter.TotalSeconds, state.Fade, state.Covering, colors, coating, state.Emission.Glow(context.Working), state.Incandescence, state.Twinkle, state.TwinkleRate,
                  state.Turbulence.Share, state.Defocus.Share, state.Radiance, state.Timing.At(context).TotalSeconds, NoiseSequence.ParticleField.Seed(state.Seed), context.Integration,
                  context.Encoding))));
}
