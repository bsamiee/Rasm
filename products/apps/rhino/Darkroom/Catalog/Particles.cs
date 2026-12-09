using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal;
using Rasm.Metal.Interop;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PointCells(ShortSideLength Spacing, float Density, float Size, float Variation, float Spread, float Softness) {
    private const float Randomness = 0.5f;
    private const float Largest = (1f - Randomness) / 2f;

    private static readonly rasm_metal_iris_parameters s_disc = Iris.Create(3, 0d, 1d, 0d, 1d).Parameters;

    public static PointCells Default { get; } = new(ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide), 0.5f, 2f * 0.2f, 0.5f, 1f, 0.5f);

    public bool Empty => Size is 0f || Density is 0f;

    public double Reach => (double)(float)Spacing * Size * Largest;

    public static PixelTable Quadrature { get; } = PixelTable.Row([.. Iris.Quadrature.Select(static node => new Vector4(node, 0f, 0f))]);

    public Cell_parameters Parameters =>
        new() { spacing = Spacing, density = Density, size = Size, variation = Variation, spread = Spread, softness = Softness, randomness = Randomness, largest = Largest, disc = s_disc };
}

internal sealed record ParticleField(
    PointCells Cells, int Layers, Angle Heading, float Speed, NoiseBasis Basis, ShortSideLength Eddy, float Evolution, float Depth, float DepthVariation, float Focus, Iris Aperture,
    float Fringe, Duration Shutter, float Fade, bool Covering, Seq<RampStop> Coating, Seq<RampStop> Colors, Blackbody Emission, float Incandescence,
    float Twinkle, float TwinkleRate, GeneratedLayer Layer, int Seed, Timing Timing) : IPixelStage<ParticleField> {
    private const int Band = 16;
    private const int Strata = 4;
    private const double Period = 1 << 24;

    public Option<ShortSideLength> Turbulence { get; init; }
    public Option<ShortSideLength> Defocus { get; init; }
    public Option<float> Radiance { get; init; }

    public static ParticleField Default { get; } = new(
        new(ShortSideLength.Create(ReferenceFrame.GreaterSide / 2f / 10f), 1f, 2f * 0.2f, 0.5f, 1f, 1f / 1.8f), 4, Angle.FromRadians(double.Atan2(0.5d, 0.4d)),
        24f * 0.05f * 0.5f * float.Hypot(0.4f, 0.5f) * (ReferenceFrame.GreaterSide / 2f), NoiseBasis.Perlin.Default, ShortSideLength.Create(ReferenceFrame.GreaterSide / 2f / 1.6f),
        1.6f * (24f * 0.05f * 0.5f) / 3200f, 4f, 1f, 1f, Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d), 0f, Duration.FromSeconds(0.5d / 24d), 0f, Covering: false, Presets.White,
        Presets.White, Blackbody.Default, 0f, 0f, 0f, GeneratedLayer.Added with { Exposure = 2f }, 0, Timing.Default) {
        Turbulence = ShortSideLength.Create(0.12f / 2f * (ReferenceFrame.GreaterSide / 2f)),
        Defocus = ShortSideLength.Create(0.01f * ReferenceFrame.GreaterSide),
        Radiance = 0f,
    };

    public static ParticleField Rain { get; } = Default with {
        Cells = PointCells.Default,
        Heading = Angle.FromDegrees(-90d),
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
        Heading = Angle.FromDegrees(90d),
        Speed = 0.4f * ReferenceFrame.GreaterSide,
        Turbulence = ShortSideLength.Create(0.03f / 2f * ReferenceFrame.GreaterSide),
        Emission = Blackbody.Default with { Cool = 1000d },
        Incandescence = 1f,
    };

    public static ParticleField CellRain { get; } = Default with {
        Covering = true,
        Radiance = None,
        Cells = Default.Cells with { Variation = 0f, Spread = 0f, Softness = 0f },
        Heading = Angle.FromDegrees(-90d),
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

    public static Fin<Option<PixelPass>> Pass(ParticleField state, PixelPass input, PassContext context) =>
        state.Cells.Empty || state.Layers < 1 || state.Aperture.Obstruction is 1d || (!state.Covering && state.Radiance.IsNone) ? Option<PixelPass>.None
            : from colors in RampTables.Of(state.Colors, context.Working)
              from coating in RampTables.Of(state.Coating, context.Working)
              from table in RampTables.Table([.. colors.Samples, .. coating.Samples, .. state.Emission.Glow(context.Working).Samples], context)
              let rule = PixelTable.Row(toSeq(Enumerable.Range(0, context.Integration.Order)).Map(node =>
                  new Vector4((float)context.Integration.GetAbscissa(node), (float)context.Integration.GetWeight(node), 0f, 0f)).AsSpan())
              let particles = state.Parameters(context)
              let lattices = toSeq(Enumerable.Range(0, state.Layers)).Bind(layer => state.Lattice(layer, context)).Strict()
              let lattice = PixelTable.Row(lattices.Bind(static held => Seq(held.Window, held.Travel, held.Slice)).AsSpan())
              from extent in PixelExtent.Validated(
                  int.CreateSaturating(lattices.Fold(0d, static (width, held) => width + ((double)held.Window.Z * held.Window.W))), ((context.Extent.Height - 1) / Band) + 1)
              from order in SortOrder.Keyed.Validated(0, @descending: true)
              let motes = new PixelPass.Sorted(
                  new PixelPass.Kernel(
                      new PixelKernel<Dust_field>(new Dust_field { particles = particles, width = (uint)context.Extent.Width, height = (uint)context.Extent.Height }) {
                          Taps = lattices.Count, Tables = [lattice],
                      },
                      [], extent),
                  order)
              let layer = new PixelKernel<Particle_layer>(new Particle_layer { particles = particles }) {
                  Taps = (long)extent.Width * (context.Integration.Order + 1), Tables = [lattice, rule, PointCells.Quadrature],
              }
              select Some(state.Layer.Over(input, new PixelPass.Kernel(layer, [motes, table], context.Extent)));

    private Particle_parameters Parameters(PassContext context) =>
        new() {
            wind = Basis.Parameters,
            glint = new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Four, NoiseBasis.Perlin.Plain.Noise.Octaves, 0f, Fractal.Fbm, 0f, 1f)).Parameters,
            cells = Cells.Parameters,
            iris = Aperture.Parameters,
            seed = NoiseStream.ParticleField.Seed(Seed).Parameters,
            velocity = Velocity,
            time = (float)Timing.At(context).TotalSeconds,
            shutter = (float)Shutter.TotalSeconds,
            depth = Depth,
            focal = (float)Focal,
            defocus = Defocus.Share,
            turbulence = Turbulence.Share,
            eddy = Eddy,
            evolution = Evolution,
            radiance = Radiance.Map(static exposure => float.Exp2(exposure)).IfNone(0f),
            incandescence = Incandescence,
            fade = Fade,
            fringe = Fringe,
            twinkle = Twinkle,
            twinkle_rate = TwinkleRate,
            band = Band,
            covering = Covering.Flag,
        };

    private Seq<(Vector4 Window, Vector4 Travel, Vector4 Slice)> Lattice(int layer, PassContext context) {
        (double middle, double spread) = ((layer + 0.5d) / Layers, DepthVariation / 2d / Layers);
        int strata = Speed * (double.Pow(Depth, spread - middle) - double.Pow(Depth, -(middle + spread))) is 0d ? 1 : Strata;
        double cell = (float)Cells.Spacing * double.Pow(Depth, -middle) * double.Sqrt(strata);
        return toSeq(Enumerable.Range(0, strata)).Map(stratum => strata is 1
            ? Stratum(cell, middle - spread, 2d * spread, context)
            : Stratum(cell, middle - spread + ((stratum + 0.5d) * 2d * spread / strata), 0d, context));
    }

    private (Vector4 Window, Vector4 Travel, Vector4 Slice) Stratum(double cell, double low, double span, PassContext context) {
        (double side, double time, double shutter) = (context.Extent.ShortSide, Timing.At(context).TotalSeconds, Shutter.TotalSeconds);
        (double nearest, double farthest) = (double.Pow(Depth, -low), double.Pow(Depth, -(low + span)));
        double support = (Aperture.Reach * (1d + (Cells.Softness / (2d * Aperture.Circumradius))) * ((Cells.Reach * nearest) + (Defocus.Share * double.Max(double.Abs(nearest - Focal), double.Abs(farthest - Focal)))))
            + (Turbulence.Share * double.Max(nearest, farthest));
        ((double Shift, double Offset, double Low, double High) across, (double Shift, double Offset, double Low, double High) down) = (Travel(Velocity.X), Travel(Velocity.Y));
        double left = double.Floor(((-context.Extent.Width / 2d / side) - support - across.Offset - across.High) / cell) - 1d;
        double right = double.Floor(((context.Extent.Width / 2d / side) + support - across.Offset - across.Low) / cell);
        double lines = double.Ceiling(((Band / side) + down.High - down.Low + (2d * support)) / cell) + 2d;
        return (
            new Vector4((float)cell, (float)left, (float)(right - left + 1d), (float)lines),
            new Vector4((float)across.Shift, (float)down.Shift, (float)across.Offset, (float)down.Offset),
            new Vector4((float)(support + down.Offset + down.High), (float)low, (float)span, 0f));

        (double Shift, double Offset, double Low, double High) Travel(double rate) =>
            (rate * nearest * time, rate * nearest * shutter) switch {
                var (travel, swept) => double.Floor(travel / cell) switch {
                    var shift => (double.Ieee754Remainder(shift, Period), travel - (shift * cell), double.Min(0d, -swept), double.Max(0d, -swept)),
                },
            };
    }

    private Vector2 Velocity => float.SinCos((float)Heading.Radians) switch { var (sin, cos) => new Vector2(Speed * cos, -Speed * sin) };

    private double Focal => double.Pow(Depth, -(double)Focus);
}
