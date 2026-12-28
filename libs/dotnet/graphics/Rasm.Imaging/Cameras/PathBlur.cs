using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Smears light along a path: one way, out of a center as a lens zooms, around it as a wheel turns, or along what moves in a clip")]
public sealed record PathBlur : IEffect<PathBlur> {
    [Description("Way from the middle of the path to its end, the same everywhere, in short sides")][Usual(-0.1d, 0.1d)] public Vector2 Travel { get; init; }
    [Description("Short sides the path runs away from the center at the rim, toward it below 0")][Usual(-0.1d, 0.1d)] public float Zoom { get; init; }
    [Description("Short sides the path runs around the center at the rim")][Usual(-0.1d, 0.1d)] public float Spin { get; init; }
    [Description("Place the zoom and the spin leave still, as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture")]
    [Range(0f, 8f)] [Usual(0d, 3d)] public float Order { get; init; } = 1f;
    [Description("Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture")]
    [Range(0f, 1f)] public float Roundness { get; init; } = 1f;
    [Description("Times the path is as long, which a mask can hold back")]
    [Range(0f, float.MaxValue)] [Usual(0d, 2d)] public Varying<float> Amount { get; init; } = 1f;

    [Description("Exposure along the path. Its seconds also follow what moves in a clip, found between its frames")]
    public Shutter Shutter { get; init; } = Shutter.Instant;
    [Description("Farthest what moves carries light over the whole exposure")]
    public ShortSideLength Farthest { get; init; } = FlowSettings.Default.Reach;

    [Description("Standard deviation of the light along the path as a share of its half, 16 for an even one")]
    [Range(0.2f, 16f)] [Usual(0.3d, 1d)] public float Softness { get; init; } = 16f;
    [Description("Share of the light that parts into its wavelengths along the path")]
    [Range(0f, 1f)] public float Dispersion { get; init; }
    [Description("Share of its own light by which a place weighs less, which keeps a single bright pixel from flickering and dims it")]
    [Range(0f, 1f)] public float Steadiness { get; init; }
    [Description("What lies beyond the picture. Left out of the mean where unset")]
    public Option<WrapMode> Border { get; init; } = WrapMode.Clamp;

    public static PathBlur Default { get; } = new() { Travel = new Vector2(0.02f, 0f) };
    public static PathBlur Wheel { get; } = new() { Spin = 0.06f };
    public static PathBlur ZoomBurst { get; } = new() { Zoom = 0.08f };
    public static PathBlur Prism { get; } = new() { Zoom = 0.02f, Order = 2f, Dispersion = 1f };
    public static PathBlur Clip { get; } = new() { Shutter = Shutter.Cine };

    private bool Follows => Shutter.Seconds > NodaTime.Duration.Zero;

    public bool Idle => Amount.Value is 0f || (this is { Travel: { X: 0f, Y: 0f }, Zoom: 0f, Spin: 0f } && !Follows);

    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + (Follows ? new EffectNeeds { Shot = true, Time = true } : EffectNeeds.None);

    [Description("None for a zoom, a spin and what moves in a clip, which the whole picture decides")]
    public Option<EffectReach> Reach(EffectContext context)
        => from places in Amount.Follows.Traverse(place => place.Reach(context)).As()
           from reads in context.Reads
           from smeared in Smeared(new Picture.Frame(), context).ToOption()
           from reach in reads(smeared).ToOption()
           select reach + places.IfNone(new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Smeared(input, context).Map(smeared => Some<EffectResult>(new Picture.Filtered(input, smeared)));

    private Fin<SmearFilter> Smeared(Picture input, EffectContext context)
        => (context.Varied(input, Amount), Follows ? context.Since(input, context.Encoding) : Option<(Picture Vectors, shading_motion_field Field, float Seconds)>.None).Apply((amount, motion) => {
            float side = amount.Magnitude * context.Canvas.ShortSide;
            return new SmearFilter(side * Travel, context.Working) {
                Center = Center, Zoom = side * Zoom, Spin = side * Spin, Order = Order, Roundness = Roundness, Shutter = Shutter with { Seconds = Shutter.Seconds * amount.Magnitude },
                Motion = motion.Map(static held => (held.Vectors, held.Field)), Reach = (float)Farthest.Pixels(context.Canvas),
                Share = amount.Shares, Softness = Softness, Dispersion = Dispersion, Steadiness = Steadiness, Border = Border,
            };
        }).As();
}

[Description("Light smeared along a path through each place, in pixels from its middle to its end: one way everywhere, away from a center, around it, or along a picture of motion")]
public sealed record SmearFilter(Vector2 Travel, Gamut Working) : ImageFilter {
    [Description("Place the zoom and the spin leave still, as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Pixels the path adds away from the center at the rim, toward it below 0")] public float Zoom { get; init; }
    [Description("Pixels the path adds around the center at the rim")] public float Spin { get; init; }
    [Description("Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture")] public float Order { get; init; } = 1f;
    [Description("Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture")] public float Roundness { get; init; } = 1f;
    [Description("Exposure along the path, and in seconds over the picture of motion")] public Shutter Shutter { get; init; } = Shutter.Instant;
    [Description("Motion the light follows around its curves, and how its vectors read")] public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
    [Description("Most pixels the motion carries light over the whole exposure")] public float Reach { get; init; } = float.PositiveInfinity;
    [Description("Share of the path at each place, from 0 to 1 in red")] public Option<Picture> Share { get; init; }
    [Description("Standard deviation of the light along the path as a share of its half, 16 for an even one")] public float Softness { get; init; } = 16f;
    [Description("Share of the light that parts into its wavelengths along the path")] public float Dispersion { get; init; }
    [Description("Share of its own light by which a place weighs less, which keeps a single bright pixel from flickering and dims it")] public float Steadiness { get; init; }
    [Description("What lies beyond the picture. Left out of the mean where unset")] public Option<WrapMode> Border { get; init; }
}
