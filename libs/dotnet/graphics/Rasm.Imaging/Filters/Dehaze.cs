using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Dehaze : IEffect<Dehaze> {
    public sealed record Measured : Dehaze {
        [Description("How strongly the brightest, clearest air sets the color of the haze")]
        [Range(0f, 8f)] public float Selectivity { get; init; } = 1f;
        [Description("Share of the short side over which the air keeps its color")]
        [Range(0.01f, 1f)] public float Spread { get; init; } = 0.07f;
    }

    public sealed record Depth : Dehaze {
        [Description("Extinction coefficient per meter")]
        [Range(0f, float.MaxValue)] public float Density { get; init; } = 0.015f;
        public Unicolour Air { get; init; } = new(ColourSpace.RgbLinear, 1d);
        public ShortSideLength RefinementRadius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
        [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    }

    public static Dehaze Default { get; } = new Measured();
    public static Seq<EffectLook<Dehaze>> Looks { get; } = [new(nameof(Measured), Default), new(nameof(Depth), new Depth()), new("Mist", new Measured { Strength = -0.5f })];

    [Description("Share of the haze removed. Negative values add haze")]
    [Range(-1f, 1f)] public float Strength { get; init; } = 0.65f;
    [Range(float.Epsilon, 1f)] public float MinimumTransmission { get; init; } = 0.1f;
    [Description("Difference from the air's color below which a pixel is sky and keeps its light")]
    [Range(0f, 1f)] public float AirTolerance { get; init; } = 0.25f;

    public EffectNeeds Needs => this is Depth { Density: not 0f } && Strength is not 0f ? new EffectNeeds { Guides = [PlaneRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return this switch { { Strength: 0f } or Depth { Density: 0f } => Option<EffectResult>.None,
            Measured measured => Removed(new HazeRemoval(Strength) { Selectivity = measured.Selectivity, Spread = measured.Spread }),
            Depth depth =>
                from distances in context.Required(PlaneRole.Depth)
                from valid in Fault.Unless(depth.Density is >= 0f and < float.PositiveInfinity, ImagingReason.Range, depth.Density)
                let veil = context.Field(new ProceduralField.DepthVeil(distances, depth.Density))
                let radius = (int)double.Round(double.Min(int.Max(context.Extent.Width, context.Extent.Height), depth.RefinementRadius.Pixels(context.Canvas)), MidpointRounding.ToEven)
                from removed in Removed(new HazeRemoval(Strength, Some(context.Working.Linear(depth.Air).AsVector3())) {
                    Veil = Some(radius is 0 ? veil : new Picture.Filtered(veil, new ImageFilter.Guided(input, radius, depth.EdgeTolerance, context.Working) { Scalar = true })),
                })
                select removed,
        };

        Fin<Option<EffectResult>> Removed(HazeRemoval haze) => Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
            Haze = haze with { MinimumTransmission = MinimumTransmission, AirTolerance = AirTolerance },
        }));
    }
}
