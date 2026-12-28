using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Bands and lines of equal value over a picture of numbers, which may be coarser than the picture drawn")]
public sealed record DrawnIsolines(Isolines Settings, Picture Numbers, ChannelSource Channel) : PictureGenerator {
    [Description("Light on each pixel in red, with the light that 0 and 1 of it stand for")]
    public Option<(Picture Picture, LevelRange Light)> Relief { get; init; }

    [Description("Where labels stand, which lines leave open")]
    public Option<Picture> Labels { get; init; }

    [Description("Primaries the colors of the bands and the ink are drawn in")]
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    [Description("Size of the whole picture, where this is a window of it")]
    public Option<PixelExtent> Canvas { get; init; }
}

public sealed record Isolines(
    [property: Description("Level interval in meters for elevation or linear light for luminance, and in powers of ten between levels of a like ratio")][property: Range(0f,
        float.MaxValue, MinimumIsExclusive = true)] [property: Usual(0.05d, 5d)] float Interval = 0.1f,
    [property: Range(1, int.MaxValue)] int IndexEvery = 5,
    [property: Range(0f, 1f)] float BandFill = 0.5f) : IEffect<Isolines> {
    public static Isolines Default { get; } = new(Interval: 1f) {
        Range = new LevelRange(-10f, 10f),
        Ramp = Ramps.Sampled(static at => new Unicolour(ColourSpace.Rgb, 0.88d, 0.9d, 0.84d, 0.18d + 0.32d * (float)at), 0f, 1f),
        Ink = new Unicolour(ColourSpace.Rgb, 0.14d, 0.11d, 0.08d, 0.75d),
    };

    public static Seq<EffectLook<Isolines>> Looks { get; } = [
        new("Luminance", new Isolines { FollowsLight = true }), new("Elevation", Default), new("Shaded Elevation", Default with { Relief = 0.6f }), new("Illuminated Contours", Default with { Light = new Vector2(-1f, -1f) }),
    ];

    [Description("Toward the light, right and down. Zero draws every contour with the stated ink")]
    public Vector2 Light { get; init; }

    [Description("Minimum gap between illuminated contours")]
    public ShortSideLength Gap { get; init; } = ShortSideLength.Create(0f);

    [Description("Least share of the width in side light")]
    [Range(0f, 1f)] public float Minimum { get; init; } = 0.25f;

    public ShortSideLength LineWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.6d));
    public ShortSideLength IndexWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3.2d));
    [Description("Joins places of equal light in the picture, in place of equal height in the scene")] public bool FollowsLight { get; init; }
    [Description("Sets levels a like ratio apart in place of a like step, as stops of light. The range then starts above 0")] public bool Logarithmic { get; init; }
    public LevelRange Range { get; init; } = new(0f, 1f);
    public float Origin { get; init; }
    public ColorRamp Ramp { get; init; } = Ramps.Grayscale;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Share by which light from the northwest shades the bands of a height")]
    [Range(0f, 1f)] public float Relief { get; init; }

    public EffectNeeds Needs => FollowsLight ? EffectNeeds.None : new() { Guides = [PlaneRole.Depth], OptionalGuides = Relief > 0f ? [PlaneRole.Normal] : [] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => (FollowsLight ? Luminance(input, context) : context.Surface.Map(Elevation))
            .Map(field => Some<EffectResult>(new EffectResult.Layer(context.Encoded(context.Generated(field with { Working = context.Working, Canvas = context.Canvas })))));

    private DrawnIsolines Luminance(Picture input, EffectContext context)
        => new(this, new Picture.Positional(
            new Picture.Transformed(context.Decoded(input), new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(rgb, context.Working.Luminance))))),
            new PositionalOperation.AlphaConversion(AlphaConvention.Straight)), ChannelSource.InputRed);

    private DrawnIsolines Elevation(ViewSurface surface)
        => new(this, surface.Read(new SurfaceReading.Height(Vector3.UnitZ, Vector3.Zero)), ChannelSource.InputRed) {
            Relief = Relief > 0f
                ? Some((surface.Read(new SurfaceReading.Lit([new EffectLamp.Distant(new Vector3(-1f, 1f, 1f), Vector3.One)]) { Ground = Vector3.UnitZ }), new LevelRange(1f - Relief, 1f)))
                : None,
        };
}
