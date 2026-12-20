using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Presentation.Editing.Properties;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [PASSES] --------------------------------------------------------------------------

public closed record Enhancement : ProceduralField {
    public sealed record Guided(PixelPass Picture, PixelPass Guide, int Radius, int Downsample, float Epsilon, Vector3 Luminance) : Enhancement;

    public sealed record Pyramid(PixelPass Picture, Seq<float> Gains, float EdgeThreshold, float Shadows, float Highlights, Vector3 Luminance) : Enhancement;

    public sealed record Haze(
        PixelPass Picture, Either<int, (PixelPass Distances, float Density)> Estimate, Vector3 Air, float Strength,
        float MinimumTransmission, int RefinementRadius, float Epsilon) : Enhancement;
}

// --- [EFFECTS] -------------------------------------------------------------------------

public sealed record GuidedFilter : IEffect<GuidedFilter>, IDomains<GuidedFilter> {
    public static GuidedFilter Default { get; } = new();
    public static Seq<DomainRule<GuidedFilter>> Domains { get; } = [DomainRule.Of(static (GuidedFilter state) => state.Guide, static _ => EffectFiles.Picture)];

    [Description("Reference for edges. Uses this picture when empty.")]
    public Option<string> Guide { get; init; }

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    [Range(1, int.MaxValue)] public int Downsample { get; init; } = 4;
    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;

    public EffectNeeds Needs => new() { Images = Guide.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Radius.Pixels(context.Extent) switch {
            < 0.5d => Option<EffectResult>.None,
            var pixels =>
                from valid in Fault.Unless(Downsample > 0 && EdgeTolerance is > 0f and <= 1f && EdgeTolerance * EdgeTolerance > 0f,
                    ImagingReason.Range, (Downsample, EdgeTolerance))
                from imported in Guide.Traverse(context.Image).As()
                let guide = imported.Map(frame => (PixelPass)new PixelPass.Filtered(
                    PixelPass.Of(frame, context.Encoding), new ImageFilter.Scale(context.Extent, Sampling.Linear))).IfNone(input)
                let radius = (int)double.Round(double.Min(pixels, int.Max(context.Extent.Width, context.Extent.Height)), MidpointRounding.AwayFromZero)
                select Some(context.Layer(new Enhancement.Guided(input, guide, radius, Downsample, EdgeTolerance * EdgeTolerance, context.Working.Luminance))),
        };
}

public sealed record DetailPyramid : IEffect<DetailPyramid> {
    public static DetailPyramid Default { get; } = new();

    [Description("Contrast multiplier for each octave, from the finest detail to the broadest")]
    public Seq<float> Gains { get; init; } = [1.35f, 1.2f, 1.08f];

    [Range(float.Epsilon, float.MaxValue)] public float EdgeThreshold { get; init; } = 0.25f;
    [Range(0f, 1f)] public float Shadows { get; init; } = 1f;
    [Range(0f, 1f)] public float Highlights { get; init; } = 0.65f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless(EdgeThreshold is > 0f and < float.PositiveInfinity && Shadows is >= 0f and <= 1f && Highlights is >= 0f and <= 1f
                && Gains.ForAll(static gain => gain is >= 0f and < float.PositiveInfinity), ImagingReason.Range, this)
           let levels = BitOperations.Log2((uint)int.Max(context.Extent.Width, context.Extent.Height))
           let gains = Gains.Take(levels).Strict()
           select gains.ForAll(static gain => gain is 1f)
               ? Option<EffectResult>.None
               : Some(context.Layer(new Enhancement.Pyramid(input, gains, EdgeThreshold, Shadows, Highlights, context.Working.Luminance)));
}

public closed record Dehaze : IEffect<Dehaze> {
    public sealed record DarkChannel : Dehaze {
        public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(12d));
    }

    public sealed record Depth : Dehaze {
        [Description("Extinction coefficient per meter")]
        [Range(0f, float.MaxValue)]
        public float Density { get; init; } = 0.015f;
    }

    public static Dehaze Default { get; } = new DarkChannel();
    public static Seq<EffectLook<Dehaze>> Looks { get; } = [new(nameof(DarkChannel), Default), new(nameof(Depth), new Depth())];

    public Unicolour Air { get; init; } = new(ColourSpace.RgbLinear, 1d);
    [Range(0f, 1f)] public float Strength { get; init; } = 0.65f;
    [Range(float.Epsilon, 1f)] public float MinimumTransmission { get; init; } = 0.15f;
    public ShortSideLength RefinementRadius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;

    public EffectNeeds Needs => this is Depth { Density: not 0f } && Strength is not 0f ? new EffectNeeds { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this switch { { Strength: 0f } or Depth { Density: 0f } => Option<EffectResult>.None,
            DarkChannel or Depth =>
                from valid in Fault.Unless(Strength is >= 0f and <= 1f && MinimumTransmission is > 0f and <= 1f && EdgeTolerance is > 0f and <= 1f
                        && EdgeTolerance * EdgeTolerance > 0f, ImagingReason.Range, this)
                let air = context.Working.Linear(Air).AsVector3()
                from balanced in Fault.Unless(air.X is > 0f and < float.PositiveInfinity
                    && air.Y is > 0f and < float.PositiveInfinity && air.Z is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, Air)
                let limit = int.Max(context.Extent.Width, context.Extent.Height)
                from estimate in this switch {
                    DarkChannel channel => Left<int, (PixelPass Distances, float Density)>(
                        (int)double.Round(double.Min(limit, channel.Radius.Pixels(context.Extent)), MidpointRounding.ToEven)),
                    Depth depth =>
                        from density in Fault.Unless(depth.Density is >= 0f and < float.PositiveInfinity, ImagingReason.Range, depth.Density)
                        from distances in context.Required(GuideRole.Depth)
                        select Right<int, (PixelPass Distances, float Density)>((distances, depth.Density)),
                }
                let refinement = (int)double.Round(double.Min(limit, RefinementRadius.Pixels(context.Extent)), MidpointRounding.ToEven)
                select Some(context.Layer(new Enhancement.Haze(input, estimate, air, Strength, MinimumTransmission, refinement, EdgeTolerance * EdgeTolerance))),
        };
}
