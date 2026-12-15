using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, float Displacement = 0.5f,
    [property: Range(0, int.MaxValue)] int Branches = 3, float Reach = 0.4f, float Taper = 0.5f, float Speed = 1f / 0.05f,
    int Seed = 0) : IEffect<Lightning> {
    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Across(0.01f / (5f - 4.5f * 0.5f), PixelExtent.Reference);
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public GeneratedLayer Layer { get; init; } = GeneratedLayer.Added with { Exposure = 3f };
    public EffectClock Clock { get; init; } = EffectClock.Default;
    public Hold Hold { get; init; } = Hold.Create(NodaTime.Duration.FromMilliseconds(50));

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) {
        Matrix3x2 frame = Placement.Frame(context.Extent);
        HashSeed seed = HashSeed.Of(NoiseStream.Lightning, Seed);
        return Some(Layer.Over(input, Style.Layer(
            new PixelPass.Generated(context.Extent, new ProceduralField.Bolt(
                frame, Length, Thickness, Displacement, Reach, Spread, Taper, 2f * Speed * (float)Hold.Held(Clock.At(context)).TotalSeconds, Depth, Branches, seed)),
            frame, context, seed)));
    }
}
