using System.ComponentModel;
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

[Description("The picture seen through a pane of glass that stands before it, pressed into figures on either side")]
public sealed record Glass : IEffect<Glass> {
    // --- [PANES]

    public static Glass Default { get; } = new();
    public static Glass Blocks { get; } = new() { Front = FieldPressing.Blocks };
    public static Glass Woven { get; } = new() { Front = FieldPressing.Basket, Pitch = ShortSideLength.Create(0.0425f) };
    public static Glass Lenses { get; } = new() { Front = FieldPressing.Cushion };
    public static Glass Frosted { get; } = new() { Front = None, Grain = GlassGrain.Default, Roughness = 0.3f };

    // --- [SIDES]

    [Description("Figure pressed into the side toward the viewer, whose lengths count in widths of a figure")]
    public Option<FieldPressing> Front { get; init; } = FieldPressing.Reeded;

    [Description("Figure of the side toward the picture")]
    public Option<FieldPressing> Back { get; init; }

    [Description("Waves or grain of the side toward the viewer, beside its figure")]
    public Option<GlassGrain> Grain { get; init; }

    [Description("Width of a figure")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    [Usual(0.01d, 0.2d)]
    public ShortSideLength Pitch { get; init; } = ShortSideLength.Create(0.085f);

    [Description("How far the side toward the viewer scatters light, which blurs the picture the more the farther it stands")]
    [Range(0d, 1d)]
    [Usual(0d, 0.6d)]
    public float Roughness { get; init; }

    [Description("How far the side toward the picture scatters light")]
    [Range(0d, 1d)]
    [Usual(0d, 0.6d)]
    public float BackRoughness { get; init; }

    // --- [PANE]

    [Description("Air between the pane and the picture, over which bent light moves")]
    [Usual(0d, 0.5d)]
    public ShortSideLength Distance { get; init; } = ShortSideLength.Create(0.15f);

    [Description("Glass between the two sides, over which light takes the tint")]
    [Usual(0d, 0.1d)]
    public ShortSideLength Thickness { get; init; } = ShortSideLength.Create(0.01f);

    [Description("Color of light that has crossed the thickness once")]
    public Unicolour Tint { get; init; } = new(ColourSpace.RgbLinear, 1d, 1d, 1d);

    [Range(1d, 4d)]
    [Usual(1.3d, 2d)]
    public float RefractiveIndex { get; init; } = 1.5f;

    [Description("How far glass parts light into its colors, as one over its Abbe number")]
    [Range(0d, 1d)]
    [Usual(0d, 0.05d)]
    public float Dispersion { get; init; }

    [Description("Radius of the corners of the pane")]
    [Usual(0d, 0.2d)]
    public ShortSideLength Corner { get; init; } = ShortSideLength.Create(0f);

    [Description("Width over which its rim falls to the side toward the picture, 0 for a cut edge")]
    [Usual(0d, 0.1d)]
    public ShortSideLength Bezel { get; init; } = ShortSideLength.Create(0f);

    [Description("What the glass shows where light bends past the left and right of the picture. A repeat needs its whole width in one drawing")]
    public WrapMode Across { get; init; } = WrapMode.Mirror;

    [Description("The same above and below it, where a repeat needs its whole height")]
    public WrapMode Down { get; init; } = WrapMode.Mirror;

    [Description("Lamps the glass mirrors. The middle of the pane stands upright at the origin, seen along the second axis of the world, and its short side is a meter long")]
    [MaxLength(32)]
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

[Description("A picture behind a pane of glass that spans the canvas. Origin is where the filtered part of it starts")]
public sealed record GlassFilter(Glass Pane, PixelExtent Canvas, Point Origin, Gamut Working) : ImageFilter;

[Description("Uneven face of poured, hammered or sandblasted glass")]
public sealed record GlassGrain {
    public static GlassGrain Default { get; } = new();

    [Description("Width of its largest waves")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    [Usual(0.002d, 0.2d)]
    public ShortSideLength Width { get; init; } = ShortSideLength.Create(0.03f);

    [Description("Height of a wave over its width")]
    [Range(0d, 1d)]
    [Usual(0d, 0.2d)]
    public float Depth { get; init; } = 0.05f;

    public Octaves Octaves { get; init; } = Octaves.Default;
    public int Seed { get; init; }
}
