using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Defringe([property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 1f) : IEffect<Defringe> {
    public static Defringe Default { get; } = new();
    public static Seq<EffectLook<Defringe>> Looks { get; } = [new("Purple", Default), new("Green", new Defringe { Hue = Angle.FromDegrees(120d) }), new("Every Hue", new Defringe { HueWidth = Angle.FromDegrees(180d) })];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    [Description("Stops across an edge that count as a full edge")]
    [Range(0.1f, 16f)] public float Contrast { get; init; } = 2f;
    public Angle Hue { get; init; } = Angle.FromDegrees(288d);
    [Description("Hues removed on each side")]
    public Angle HueWidth { get; init; } = Angle.FromDegrees(60d);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f || (float)Radius is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.FringeRemoval(
                (float)Radius.Pixels(context.Canvas), Contrast, Amount, (float)Hue.Revolutions, (float)HueWidth.Revolutions, context.Working)));
}
