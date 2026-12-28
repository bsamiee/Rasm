using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class IsolineSource {
    public static readonly IsolineSource Luminance = new();
    public static readonly IsolineSource Elevation = new();
}

public sealed record Isolines(
    [property: Description("Level interval in meters for elevation or linear light for luminance")][property: Range(0f,
        float.MaxValue, MinimumIsExclusive = true)] float Interval = 0.1f,
    [property: Range(1, int.MaxValue)] int IndexEvery = 5,
    [property: Range(0f, 1f)] float BandFill = 0.5f) : IEffect<Isolines>, IDomains<Isolines> {
    public static Seq<DomainRule<Isolines>> Domains { get; } = [
        DomainRule.Of(static (Isolines state) => state.Interval, static _ => Scale.Free.Above(0d) with { Usual = Some((0.05d, 5d)) }),
    ];

    public static Isolines Default { get; } = new(Interval: 1f) {
        Range = new LevelRange(-10f, 10f),
        Ramp = Ramps.Sampled(static at => new Unicolour(ColourSpace.Rgb, 0.88d, 0.9d, 0.84d, 0.18d + 0.32d * (float)at), 0f, 1f),
        Ink = new Unicolour(ColourSpace.Rgb, 0.14d, 0.11d, 0.08d, 0.75d),
    };

    public static Seq<EffectLook<Isolines>> Looks { get; } = [
        new(nameof(IsolineSource.Luminance), new Isolines { Source = IsolineSource.Luminance }),
        new(nameof(IsolineSource.Elevation), Default),
    ];

    public ShortSideLength LineWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.6d));
    public ShortSideLength IndexWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3.2d));
    public IsolineSource Source { get; init; } = IsolineSource.Elevation;
    public LevelRange Range { get; init; } = new(0f, 1f);
    public float Origin { get; init; }
    public ColorRamp Ramp { get; init; } = Ramps.Grayscale;
    public Unicolour Ink { get; init; } = Css.Black;

    public EffectNeeds Needs => Source == IsolineSource.Elevation ? new() { Guides = [PlaneRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from field in Source.Switch((Picture: input, Context: context),
               luminance: static held => Luminance(held.Picture, held.Context),
               elevation: static held => Elevation(held.Context))
           from ramp in context.Ramp(Ramp)
           select Some(context.Layer(
               new Drafting.Bands(
                   field.Scalar, field.Channel, this,
                   (float)LineWidth.Pixels(context.Canvas), (float)IndexWidth.Pixels(context.Canvas),
                   ramp, context.Working.Linear(Ink)),
               context.Encoded));

    private static Fin<(Picture Scalar, ChannelSource Channel)> Luminance(Picture input, EffectContext context)
        => (new Picture.Positional(
            new Picture.Point(context.Decoded(input), new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(rgb, context.Working.Luminance))))),
            new PositionalOperation.Unpremultiply()), ChannelSource.InputRed);

    private static Fin<(Picture Scalar, ChannelSource Channel)> Elevation(EffectContext context)
        => context.Surface.Map(static (Picture Scalar, ChannelSource Channel) (surface) => (surface.Positions, ChannelSource.InputBlue));
}
