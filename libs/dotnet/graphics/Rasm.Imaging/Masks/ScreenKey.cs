using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ScreenKey(Seq<Unicolour> Backings) : IEffect<ScreenKey>, IDomains<ScreenKey> {
    public static ScreenKey Default { get; } = new([new Unicolour(ColourSpace.Rgb, 0d, 1d, 0d)]);

    public static Seq<EffectLook<ScreenKey>> Looks { get; } = [
        new("Green", Default), new("Blue", new ScreenKey([new Unicolour(ColourSpace.Rgb, 0d, 0d, 1d)])),
    ];

    public static Seq<DomainRule<ScreenKey>> Domains { get; } = [
        DomainRule.Of(static (ScreenKey state) => state.Plate, static _ => EffectFiles.Picture),
        DomainRule.Of(static (ScreenKey state) => state.Ground, static _ => EffectFiles.Picture),
    ];

    public Option<string> Plate { get; init; }
    public Option<string> Ground { get; init; }
    public Unicolour Light { get; init; } = new(ColourSpace.Rgb, 0d);
    public Option<Coverage> Core { get; init; }
    public Option<Coverage> Holdout { get; init; }

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)] public Fraction Balance { get; init; } = Fraction.Half;

    public LevelRange Bounds { get; init; } = new ChromaKey().Bounds;
    public Fraction Spill { get; init; } = Fraction.Half;

    public EffectNeeds Needs => Seq(Core, Holdout).Somes().Fold(new EffectNeeds { Images = Plate.ToSeq() + Ground.ToSeq() }, static (needs, place) => needs + place.Needs);

    public Option<EffectReach> Reach(EffectContext context)
        => EffectReach.Widest(Seq(Core, Holdout).Somes(), place => place.Reach(context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from plate in Plate.Traverse(Image).As()
               from ground in Ground.Traverse(Image).As()
               from core in Core.Traverse(place => place.Share(input, context)).As()
               from holdout in Holdout.Traverse(place => place.Share(input, context)).As()
               select Some<EffectResult>(new Picture.Positional(input, new ChromaKey(plate.IsSome ? [] : Backings.Map(Linear)) {
                   Plate = plate, Ground = ground, Light = Linear(Light), Core = core, Holdout = holdout, Balance = (float)Balance, Bounds = Bounds, Spill = (float)Spill,
               }));

        Vector3 Linear(Unicolour color) => context.Working.Linear(color).AsVector3();

        Fin<Picture> Image(string path) => context.Image(path).Map(frame => {
            Picture light = Picture.Of(frame, context.Encoding);
            return context.Window.IsNone ? light : new Picture.Filtered(light, new ImageFilter.Scale(context.Extent, Resampling.Linear) { Window = context.Window });
        });
    }
}
