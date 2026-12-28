using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EngravingRelief {
    public static readonly EngravingRelief Height = new();
    public static readonly EngravingRelief Normal = new();
}

public sealed record LineEngraving : IEffect<LineEngraving>, IDomains<LineEngraving> {
    public static LineEngraving Default { get; } = new();

    public static Seq<DomainRule<LineEngraving>> Domains { get; } = [
        DomainRule.Of(static (LineEngraving state) => state.Map, static _ => EffectFiles.Picture),
    ];

    [Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    public Hatch_layer First { get; init; } = MediaTypes.hatch_layer_engraved;
    public Hatch_layer Crossing { get; init; } = MediaTypes.hatch_layer_engraved_crossing;
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);

    [Description("Share in which lines turn along the form of the picture")]
    [Range(0f, 1f)] public float Following { get; init; }

    [Description("Share in which lines swell until they lay as much ink as the picture is dark")]
    [Range(0f, 1f)] public float Toning { get; init; }

    public float Bend { get; init; } = 1f;
    public Option<string> Map { get; init; }
    public EngravingRelief Relief { get; init; } = EngravingRelief.Height;

    public EffectNeeds Needs => new() { Images = Map.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        return from valid in Fault.Unless((float)Spacing > 0f && float.IsFinite(Bend), ImagingReason.Range, (Spacing, Bend))
               from map in Map.Traverse(context.Image).As()
               let spacing = float.Max(1f, (float)Spacing.Pixels(context.Canvas))
               let drawn = new Picture.Filtered(input.Converted(context.Encoding, light), new ImageFilter.Hatched(
                   [First with { spacing = spacing }, Crossing with { spacing = spacing }], context.Working.Linear(Ink), context.Working.Linear(Paper), context.Working) {
                   Hand = Angle.Zero, Following = Following, Toning = Toning,
                   Relief = map.Map(frame => (Relief.Map(height: Hatch_relief.height, normal: Hatch_relief.normal), Picture.Of(frame), Bend)),
               })
               select Some<EffectResult>(drawn.Converted(light, context.Encoding));
    }
}
