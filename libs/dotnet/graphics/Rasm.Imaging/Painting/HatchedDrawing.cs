using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using UnitsNet;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RowRelief {
    [Description("Height of the surface, in red")] public static readonly RowRelief Height = new();
    [Description("Normal map of the surface")] public static readonly RowRelief Normal = new();
}

[Description("A drawing in layers of strokes that cross, run along what is drawn and swell with the dark")]
public sealed record HatchedDrawing(
    [property: Description("Layers of strokes, each laid by a pen or cut by a knife. Their spacings count in times that of the first")] Seq<Hatch_layer> Layers)
    : IEffect<HatchedDrawing>, IDomains<HatchedDrawing> {
    // --- [HANDS]

    public static HatchedDrawing Default { get; } = new([hatch_layer_engraved, hatch_layer_engraved_crossing]);
    public static HatchedDrawing AlongForm { get; } = Default with { Form = Some(new FormGuides()), Toning = 1f };
    [Description("Engraving after Hendrick Goltzius. Where the second family of lines breaks off toward the light, dots stand in the lozenges between the two")]
    public static HatchedDrawing DotAndLozenge { get; } = AlongForm with {
        Layers = [hatch_layer_engraved, hatch_layer_engraved_crossing with { marks = hatch_layer_engraved_crossing.marks with { breaking = 0.7f }, counted = 1u }, hatch_layer_engraved_dots],
    };
    public static HatchedDrawing Pen { get; } = AlongForm with { Layers = [hatch_layer_pen, hatch_layer_pen with { marks = hatch_layer_pen.marks with { onset = 0.25f }, angle = 0.9f }] };
    public static HatchedDrawing Sketch { get; } = AlongForm with { Layers = [hatch_layer_sketched] };
    public static HatchedDrawing Dots { get; } = AlongForm with { Layers = [hatch_layer_dotted] };
    public static HatchedDrawing WoodEngraving { get; } = AlongForm with { Layers = [hatch_layer_cut] };
    public static HatchedDrawing CutLines { get; } = AlongForm with { Layers = [hatch_layer_engraved, hatch_layer_cut] };

    public static Seq<DomainRule<HatchedDrawing>> Domains { get; } = [
        DomainRule.Of(static (HatchedDrawing state) => state.Map, static _ => EffectFiles.Picture),
    ];

    // --- [SETTINGS]

    [Description("Distance between the rows of the first layer")]
    [Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));

    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);

    [Description("What the rows run along, in place of straight rows")]
    public Option<FormGuides> Form { get; init; }

    [Description("Share in which rows turn along it")]
    [Range(0f, 1f)] public float Following { get; init; } = 1f;

    [Description("Direction of the hand, for straight rows and wherever nothing shows a form")]
    public Angle Hand { get; init; } = Angle.Zero;

    [Description("Least step of lightness or color that rows stop at as at an outline. 0 lets them pass")]
    [Range(0f, 1f)] public float Contrast { get; init; }

    [Description("Share in which strokes swell until all layers leave as much ink as the picture is dark")]
    [Range(0f, 1f)] public float Toning { get; init; }

    [Description("Picture of a surface whose relief moves the rows")]
    public Option<string> Map { get; init; }

    public RowRelief Relief { get; init; } = RowRelief.Height;

    [Description("Pixels a row moves for a full slope of that surface")]
    public float Bend { get; init; } = 1f;

    public int Seed { get; init; }

    // --- [DRAWING]

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None) + new EffectNeeds { Images = Map.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        Picture seen = input.Converted(context.Encoding, light);
        float scale = (float)Spacing.Pixels(context.Canvas) / Layers.Head.Map(static layer => layer.spacing).IfNone(1f);
        Seq<Hatch_layer> laid = Layers.Map(layer => layer with { spacing = float.Max(1f, scale * layer.spacing) }).Strict();
        float closest = laid.Fold(float.PositiveInfinity, static (held, layer) => float.Min(held, layer.spacing));
        return from valid in Fault.Unless(
                   Layers.Count is >= 1 and <= hatch_most_layers && float.IsNormal(scale) && scale > 0f && float.IsFinite(closest) && float.IsFinite(Bend), ImagingReason.Range,
                   (Layers.Count, Spacing, Bend))
               from map in Map.Traverse(context.Image).As()
               from lead in Form.Traverse(guides => guides.Led(seen, light, 0.5f * closest, context)).As()
               let drawn = new Picture.Filtered(seen, new ImageFilter.Hatched(laid, context.Working.Linear(Ink), context.Working.Linear(Paper), context.Working) {
                   Hand = Hand, Lead = lead.IfNone(static () => new FormLead()), Following = Form.IsSome ? Following : 0f, Smoothing = 0.5d * closest, Contrast = Contrast, Toning = Toning, Seed = uint.CreateTruncating(Seed),
                   Relief = map.Map(frame => (Relief.Map(height: Hatch_relief.height, normal: Hatch_relief.normal), Picture.Of(frame), Bend)),
               })
               select Some<EffectResult>(drawn.Converted(light, context.Encoding));
    }
}
