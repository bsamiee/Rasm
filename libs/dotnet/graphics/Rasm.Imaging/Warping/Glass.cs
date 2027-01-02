using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Glass : IEffect<Glass> {
    public static Glass Default { get; } = new();
    public static Glass Blocks { get; } = new() { Front = FieldPressing.Blocks };
    public static Glass Woven { get; } = new() { Front = FieldPressing.Basket, Pitch = ShortSideLength.Create(0.0425f) };
    public static Glass Lenses { get; } = new() { Front = FieldPressing.Cushion };
    public static Glass Frosted { get; } = new() { Front = None, Grain = GlassGrain.Default, Roughness = 0.3f };

    public Option<FieldPressing> Front { get; init; } = FieldPressing.Reeded;
    public Option<FieldPressing> Back { get; init; }
    public Option<GlassGrain> Grain { get; init; }

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    [Usual(0.01d, 0.2d)]
    public ShortSideLength Pitch { get; init; } = ShortSideLength.Create(0.085f);

    [Range(0d, 1d)]
    [Usual(0d, 0.6d)]
    public float Roughness { get; init; }

    [Range(0d, 1d)]
    [Usual(0d, 0.6d)]
    public float BackRoughness { get; init; }

    [Usual(0d, 0.5d)]
    public ShortSideLength Distance { get; init; } = ShortSideLength.Create(0.15f);

    [Usual(0d, 0.1d)]
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(0.01f);

    public Unicolour Tint { get; init; } = new(ColourSpace.RgbLinear, 1d, 1d, 1d);

    [Range(1d, 4d)]
    [Usual(1.3d, 2d)]
    public float RefractiveIndex { get; init; } = 1.5f;

    [Range(0d, 1d)]
    [Usual(0d, 0.05d)]
    public float Dispersion { get; init; }

    [Usual(0d, 0.2d)]
    public ShortSideLength Corner { get; init; } = ShortSideLength.Create(0f);

    [Range(0d, 1d)]
    public float CornerSmoothness { get; init; } = 1f;

    [Usual(0d, 0.1d)]
    public ShortSideLength Bezel { get; init; } = ShortSideLength.Create(0f);

    [Range(0.6d, 32d)]
    [Usual(1d, 8d)]
    public float Edge { get; init; } = 2f;

    [Range(0d, 0.9d)]
    [Usual(0d, 0.5d)]
    public float Fillet { get; init; }

    [Range(0.1d, 8d)]
    [Usual(0.5d, 1d)]
    public float Roundness { get; init; } = 0.5f;

    [Range(1, 256)]
    [Usual(8d, 64d)]
    public int Samples { get; init; } = 64;

    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(100d);
    public WrapMode Across { get; init; } = WrapMode.Mirror;
    public WrapMode Down { get; init; } = WrapMode.Mirror;
    public Seq<EffectLamp> Lamps { get; init; }

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reach(new GlassFilter(this, context.Canvas, Point.Empty, context.Working));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorEncoding.Linear(context.Working);
        return Fault.Unless(
                (Across is not WrapMode.Periodic || context.Extent.Width == context.Canvas.Width) && (Down is not WrapMode.Periodic || context.Extent.Height == context.Canvas.Height),
                ImagingReason.Unsupported, (Across, Down, context.Extent, context.Canvas))
            .Map(_ => Some<EffectResult>(new Picture.Filtered(input.Converted(context.Encoding, light),
                new GlassFilter(this, context.Canvas, context.Origin, context.Working)).Converted(light, context.Encoding)));
    }
}

public sealed record GlassFilter(Glass Pane, PixelExtent Canvas, Point Origin, Gamut Working) : ImageFilter;

public sealed record GlassGrain {
    public static GlassGrain Default { get; } = new();

    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    [Usual(0.002d, 0.2d)]
    public ShortSideLength Width { get; init; } = ShortSideLength.Create(0.03f);

    [Range(0d, 1d)]
    [Usual(0d, 0.2d)]
    public float Depth { get; init; } = 0.05f;

    public Octaves Octaves { get; init; } = Octaves.Default;
    public int Seed { get; init; }
}
