using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EngravingRelief {
    public static readonly EngravingRelief Height = new();
    public static readonly EngravingRelief Normal = new();
}

public closed partial record Printing {
    public sealed record Engraving(PixelPass Picture, PixelPass Palette, Option<(EngravingRelief Kind, PixelPass Picture)> Relief,
        Engraved_lines First, Engraved_lines Crossing, float Spacing, float Bend) : Printing;
}

public sealed record LineEngraving : IEffect<LineEngraving>, IDomains<LineEngraving> {
    public static LineEngraving Default { get; } = new();

    public static Seq<DomainRule<LineEngraving>> Domains { get; } = [
        DomainRule.Of(static (LineEngraving state) => state.Map, static _ => EffectFiles.Picture),
    ];

    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    public Engraved_lines First { get; init; } = MediaTypes.engraved_lines_first;
    public Engraved_lines Crossing { get; init; } = MediaTypes.engraved_lines_crossing;
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
    public float Bend { get; init; } = 1f;
    public Option<string> Map { get; init; }
    public EngravingRelief Relief { get; init; } = EngravingRelief.Height;

    public EffectNeeds Needs => new() { Images = Map.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless((float)Spacing > 0f && float.IsFinite(Bend), ImagingReason.Range, (Spacing, Bend))
           from map in Map.Traverse(context.Image).As()
           from palette in context.Table([Ink, Paper])
           select Some(context.Picture(new Printing.Engraving(
               input, palette, map.Map(frame => (Relief, PixelPass.Of(frame))), First, Crossing, (float)Spacing.Pixels(context.Extent), Bend)));
}
