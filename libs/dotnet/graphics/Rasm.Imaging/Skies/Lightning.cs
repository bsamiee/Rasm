using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, [property: Range(0d, double.PositiveInfinity), Usual(0d, 1d)] float Displacement = 0.36f,
    [property: Range(0, (1 << ProceduralField.Bolt.Levels) - 1)] int Branches = 16,
    [property: Range(0d, double.PositiveInfinity), Usual(0d, 1d)] float Reach = 0.46f, [property: Range(0d, double.PositiveInfinity), Usual(0d, 1d)] float Taper = 0.48f,
    [property: Description("Flashes each second")][property: Usual(0d, 20d)] float Speed = 5f,
    int Seed = 0) : IEffect<Lightning> {
    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(0.00085f);
    [Range(0d, 1d)] public float BranchChance { get; init; } = 0.68f;
    [Description("Share of displacement retained at each subdivision")]
    [Range(0d, 1d)] public float Roughness { get; init; } = 0.58f;
    [Range(1, int.MaxValue)] public int Strokes { get; init; } = 3;
    [Description("Distance over which air lets 1/e of the light through")] public ShortSideLength GlowReach { get; init; } = ShortSideLength.Create(0.015f);
    [Description("Light at the edge of a stroke in stops relative to its core")][Usual(-6d, 2d)] public Option<float> Glow { get; init; } = -0.3f;
    [Description("Stops of extra exposure during a stroke")][Usual(0d, 4d)] public float SceneFlash { get; init; }
    [Description("Brightness of the bolt in stops")][Usual(-4d, 8d)] public float Radiance { get; init; } = 2.4f;
    public Unicolour Corona { get; init; } = new(ColourSpace.RgbLinear, 0.1d, 0.24d, 1d);
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public bool Idle => (float)Length is 0f || (float)Thickness is 0f;

    public EffectNeeds Needs => Speed is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Matrix3x2 frame = context.Frame(Placement);
        double time = Speed * Clock.At(context).Held.TotalSeconds;
        double flash = double.Floor(time);
        float phase = (float)((time - flash) * Strokes);
        float pulse = float.Max(1f - (phase - float.Floor(phase)), 1e-4f);
        HashSeed seed = context.Seeded(Seed, BitConverter.SingleToUInt32Bits((float)flash));
        Picture field = context.Field(new ProceduralField.Bolt(
            frame, Length, Thickness, Displacement, Reach, Spread, Taper, 0f, Depth, Branches, seed, Roughness, BranchChance, GlowReach, Glow));
        Picture channel = Style.Drawn(field, frame, context, seed);
        Picture emission = new Picture.Positional(field,
            new PositionalOperation.Channels(field, ChannelSource.InputAlpha, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputAlpha));
        Picture corona = new Picture.Point(emission, new ColorTransform.Affine(Matrix4x4.Create(
            Style.Fill.Map(context.Working.Linear).IfNone(Vector4.Zero) with { W = 0f }, Vector4.Zero, context.Working.Linear(Corona) with { W = 0f }, Vector4.UnitW)));
        Picture lit = Glow.IsNone || GlowReach <= 0f ? channel : BlendingMode.Normal.Layered(corona, channel, 1f, []);
        return Some<EffectResult>(new EffectResult.Layer(lit.Exposed(Radiance + float.Log2(pulse))) { Backdrop = SceneFlash is 0f ? None : Some(input.Exposed(SceneFlash * pulse)) });
    }
}
