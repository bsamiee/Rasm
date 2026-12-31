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

public sealed record PathBlur : IEffect<PathBlur> {
    public static PathBlur Default { get; } = new() { Travel = new Vector2(0.02f, 0f) };
    public static PathBlur Wheel { get; } = new() { Spin = 0.06f };
    public static PathBlur ZoomBurst { get; } = new() { Zoom = 0.08f };
    public static PathBlur Prism { get; } = new() { Zoom = 0.02f, Order = 2f, Dispersion = 1f };
    public static PathBlur Clip { get; } = new() { Shutter = Shutter.Cine };

    [Usual(-0.1d, 0.1d)] public Vector2 Travel { get; init; }

    [Usual(-0.1d, 0.1d)] public float Zoom { get; init; }

    [Usual(-0.1d, 0.1d)] public float Spin { get; init; }

    [Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);

    [Range(0f, 8f)][Usual(0d, 3d)] public float Order { get; init; } = 1f;

    [Range(0f, 1f)] public float Roundness { get; init; } = 1f;

    [Range(0f, float.MaxValue)][Usual(0d, 2d)] public Varying<float> Amount { get; init; } = 1f;

    public Shutter Shutter { get; init; } = Shutter.Instant;
    public ShortSideLength Farthest { get; init; } = FlowSettings.Default.Reach;

    [Range(0.2f, 16f)][Usual(0.3d, 1d)] public float Softness { get; init; } = 16f;

    [Range(0f, 1f)] public float Dispersion { get; init; }

    [Range(0f, 1f)] public float Steadiness { get; init; }

    public Option<WrapMode> Border { get; init; } = WrapMode.Clamp;

    private bool Follows => Shutter.Seconds > NodaTime.Duration.Zero;
    public bool Idle => Amount.Value is 0f || (this is { Travel: { X: 0f, Y: 0f }, Zoom: 0f, Spin: 0f } && !Follows);
    public EffectNeeds Needs => EffectNeeds.FromSettings(this) + (Follows ? new EffectNeeds { Shot = true, Time = true } : EffectNeeds.None);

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

public sealed record SmearFilter(Vector2 Travel, Gamut Working) : ImageFilter {
    public Vector2 Center { get; init; } = new(0.5f);
    public float Zoom { get; init; }
    public float Spin { get; init; }
    public float Order { get; init; } = 1f;
    public float Roundness { get; init; } = 1f;
    public Shutter Shutter { get; init; } = Shutter.Instant;
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
    public float Reach { get; init; } = float.PositiveInfinity;
    public Option<Picture> Share { get; init; }
    public float Softness { get; init; } = 16f;
    public float Dispersion { get; init; }
    public float Steadiness { get; init; }
    public Option<WrapMode> Border { get; init; }
}
