using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Drafting : ProceduralField {
    public sealed record SurfaceMarks(PixelPass Positions, Option<PixelPass> NormalMap, PixelPass Light, Gamut Working, SurfacePrint Print, float Spacing) : Drafting;

    public sealed record Bands(
        PixelPass Scalar, ChannelSource Channel, Isolines Contours, float LineWidth, float IndexWidth, RampTable Ramp, Vector4 Ink, Option<PixelPass> LabelMask = default) : Drafting;
}

public closed record SurfacePrint : IEffect<SurfacePrint>, IDomains<SurfacePrint> {
    public static SurfacePrint Default { get; } = new Hatch();
    public static Seq<EffectLook<SurfacePrint>> Looks { get; } = [new(nameof(Hatch), Default), new(nameof(Dots), new Dots())];

    public static Seq<DomainRule<SurfacePrint>> Domains { get; } = [
        DomainRule.Of(static (SurfacePrint state) => state.Angle, static _ => Scale.Angle with { Curve = new ScaleCurve.Periodic(double.Tau) }),
        DomainRule.Of(static (SurfacePrint state) => state.Spacing, static _ => Scale.Free.Above(0d) with { Usual = Some((0.002d, 0.03d)) }),
    ];

    [Description("Spacing between marks as a share of the shorter frame edge")]
    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));

    public UnitsNet.Angle Angle { get; init; } = UnitsNet.Angle.FromDegrees(45d);
    public Unicolour Paper { get; init; } = Css.White;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Sharpness of triplanar blending, with zero using only the strongest projection")]
    public float ProjectionSharpness { get; init; } = 4f;
    [Description("Gamma of light before converting it to mark density")]
    public float ToneGamma { get; init; } = 2.2f;
    [Description("Minimum projected aspect when choosing the mark scale")]
    public Option<Fraction> MinimumProjectionAspect { get; init; }

    public EffectNeeds Needs => new() { Guides = [GuideRole.Depth, GuideRole.Normal] };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from camera in context.View
           from depth in context.Required(GuideRole.Depth)
           let spacing = float.Max(1f, (float)Spacing.Pixels(context.Extent))
           let positions = new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity))
           let light = new PixelPass.Point(input, context.Signal.Decode)
           select Some(context.Layer(
               new Drafting.SurfaceMarks(positions, context.Guide(GuideRole.Normal), light, context.Working, this, spacing),
               drawing => new PixelPass.Point(drawing, context.Signal.Encode)));

    public sealed record Hatch(
        [property: Range(0f, 0.45f)] float Wobble = 0.1f,
        [property: Range(0f, 0.5f)] float Width = 0.34f,
        [property: Range(0f, 1f)] float CrossThreshold = 0.52f,
        [property: Range(0f, 1f)] float CrossSoftness = 0.22f) : SurfacePrint;

    public sealed record Dots(
        [property: Range(0f, float.MaxValue)] float Contrast = 1f,
        [property: Range(0f, 0.707107f)] float Radius = 0.48f) : SurfacePrint;
}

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

    public EffectNeeds Needs => Source == IsolineSource.Elevation ? new() { Guides = [GuideRole.Depth] } : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from field in Source.Switch((Picture: input, Context: context),
               luminance: static held => Luminance(held.Picture, held.Context),
               elevation: static held => Elevation(held.Context))
           from ramp in context.Ramp(Ramp)
           select Some(context.Layer(
               new Drafting.Bands(
                   field.Scalar, field.Channel, this,
                   (float)LineWidth.Pixels(context.Extent), (float)IndexWidth.Pixels(context.Extent),
                   ramp, context.Working.Linear(Ink)),
               contour => new PixelPass.Point(contour, context.Signal.Encode)));

    private static Fin<(PixelPass Scalar, ChannelSource Channel)> Luminance(PixelPass input, EffectContext context)
        => (new PixelPass.Positional(
            new PixelPass.Point(new PixelPass.Point(input, context.Signal.Decode),
                new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(rgb, context.Working.Luminance))))),
            new PositionalOperation.Unpremultiply()), ChannelSource.InputRed);

    private static Fin<(PixelPass Scalar, ChannelSource Channel)> Elevation(EffectContext context)
        => (context.View, context.Required(GuideRole.Depth))
            .Apply(static (PixelPass Scalar, ChannelSource Channel) (camera, depth) =>
                (new PixelPass.Positional(depth, new PositionalOperation.WorldPosition(camera, Matrix4x4.Identity)), ChannelSource.InputBlue)).As();
}
