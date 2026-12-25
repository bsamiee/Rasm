using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Atmosphere;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Lightning(
    [property: Range(0, ProceduralField.Bolt.Levels)] int Depth = ProceduralField.Bolt.Levels, float Displacement = 0.36f,
    [property: Range(0, (1 << ProceduralField.Bolt.Levels) - 1)] int Branches = 16, float Reach = 0.46f, float Taper = 0.48f,
    [property: Description("Flashes each second")] float Speed = 5f,
    int Seed = 0) : IEffect<Lightning>, IDomains<Lightning> {
    public static Seq<DomainRule<Lightning>> Domains { get; } = [
        DomainRule.Of(static (Lightning state) => state.Displacement, static _ => Scale.Free with { Usual = Some((0d, 1d)) }),
    ];

    public static Lightning Default { get; } = new();

    public FieldPlacement Placement { get; init; } = FieldPlacement.Default;
    public ShortSideLength Length { get; init; } = ShortSideLength.Create(1f / 2f);
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(0.00085f);
    [Range(0d, 1d)] public float BranchChance { get; init; } = 0.68f;
    [Description("Share of displacement retained at each subdivision")]
    [Range(0d, 1d)] public float Roughness { get; init; } = 0.58f;
    [Range(1, int.MaxValue)] public int Strokes { get; init; } = 3;
    [Description("Distance over which air lets 1/e of the light through")] public ShortSideLength GlowReach { get; init; } = ShortSideLength.Create(0.015f);
    [Description("Light at the edge of a stroke in stops relative to its core")] public Option<float> Glow { get; init; } = -0.3f;
    [Description("Stops of extra exposure during a stroke")] public float SceneFlash { get; init; }
    [Description("Brightness of the bolt in stops")] public float Radiance { get; init; } = 2.4f;
    public Unicolour Corona { get; init; } = new(ColourSpace.RgbLinear, 0.1d, 0.24d, 1d);
    public Angle Spread { get; init; } = Angle.FromRadians(0.5m);
    public ShapeStyle Style { get; init; } = ShapeStyle.Default;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public EffectNeeds Needs => Speed is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (float)Length is 0f || (float)Thickness is 0f ? Option<EffectResult>.None :
            from valid in Fault.Unless(
                Depth is >= 0 and <= ProceduralField.Bolt.Levels && Branches is >= 0 and < (1 << ProceduralField.Bolt.Levels)
                && Displacement is >= 0f and < float.PositiveInfinity && Reach is >= 0f and < float.PositiveInfinity && Taper is >= 0f and < float.PositiveInfinity
                && BranchChance is >= 0f and <= 1f && Roughness is >= 0f and <= 1f && Strokes >= 1 && float.IsFinite(Radiance) && float.IsFinite(SceneFlash)
                && Glow.ForAll(float.IsFinite) && float.IsFinite(Speed) && double.IsFinite(Spread.Radians.ToDouble()),
                ImagingReason.Range, (Depth, Branches, Displacement, Reach, Taper, BranchChance, Roughness, Strokes, Radiance, SceneFlash, Glow, Speed, Spread))
            let frame = Placement.Frame(context.Extent)
            let time = Speed * Clock.At(context).Held.TotalSeconds
            let flash = double.Floor(time)
            let phase = (float)((time - flash) * Strokes)
            let pulse = float.Max(1f - (phase - float.Floor(phase)), 1e-4f)
            let seed = HashSeed.Of<Lightning>(Seed, BitConverter.SingleToUInt32Bits((float)flash))
            let field = context.Field(new ProceduralField.Bolt(
                frame, Length, Thickness, Displacement, Reach, Spread, Taper, 0f, Depth, Branches, seed, Roughness, BranchChance, GlowReach, Glow))
            let channel = Style.Drawn(field, frame, context, seed)
            let emission = new PixelPass.Positional(field,
                new PositionalOperation.Channels(field, ChannelSource.InputAlpha, ChannelSource.InputGreen, ChannelSource.InputBlue, ChannelSource.InputAlpha))
            let corona = new PixelPass.Point(emission, new ColorTransform.Affine(Matrix4x4.Create(
                Style.Fill.Map(context.Working.Linear).IfNone(Vector4.Zero) with { W = 0f }, Vector4.Zero, context.Working.Linear(Corona) with { W = 0f }, Vector4.UnitW)))
            let lit = Glow.IsNone || GlowReach <= 0f ? channel : BlendingMode.Normal.Layered(corona, channel, 1f, [])
            let light = lit.Exposed(Radiance + float.Log2(pulse))
            select Some<EffectResult>(new EffectResult.Layer(light) { Backdrop = SceneFlash is 0f ? None : Some(input.Exposed(SceneFlash * pulse)) });
}
