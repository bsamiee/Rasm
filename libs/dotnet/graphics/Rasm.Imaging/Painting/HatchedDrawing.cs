using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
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

[Description("A drawing in layers of strokes that cross, run along what is drawn and swell with the dark")]
public sealed record HatchedDrawing(
    [property: Description("Layers of strokes, each laid by a pen or cut by a knife. Their spacings count in times that of the first")] Seq<HatchLayer> Layers)
    : IEffect<HatchedDrawing>, IDomains<HatchedDrawing> {
    // --- [HANDS]

    public static HatchedDrawing Default { get; } = new([HatchLayer.Engraved, HatchLayer.EngravedCrossing]);
    public static HatchedDrawing AlongForm { get; } = Default with { Form = Some(new FormGuides()), Toning = 1f };
    [Description("Engraving after the Farnese Hercules by Hendrick Goltzius. Where the second family of lines breaks off toward the light, dots stand in the lozenges between the two")]
    public static HatchedDrawing DotAndLozenge { get; } = AlongForm with {
        Layers = [HatchLayer.Engraved, HatchLayer.EngravedCrossing with { Marks = HatchLayer.EngravedCrossing.Marks with { Breaking = 0.7f }, Counted = 1 }, HatchLayer.EngravedDots],
    };
    public static HatchedDrawing Pen { get; } = AlongForm with { Layers = [HatchLayer.Pen, HatchLayer.Pen with { Marks = HatchLayer.Pen.Marks with { Onset = 0.25f }, Angle = Angle.FromRadians(0.9d) }] };
    public static HatchedDrawing Sketch { get; } = AlongForm with { Layers = [HatchLayer.Sketched] };
    public static HatchedDrawing Dots { get; } = AlongForm with { Layers = [HatchLayer.Dotted] };
    public static HatchedDrawing WoodEngraving { get; } = AlongForm with { Layers = [HatchLayer.Cut] };
    public static HatchedDrawing CutLines { get; } = AlongForm with { Layers = [HatchLayer.Engraved, HatchLayer.Cut] };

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

    public HatchRelief Relief { get; init; } = HatchRelief.Height;

    [Description("Pixels a row moves for a full slope of that surface")]
    [Range(double.NegativeInfinity, double.PositiveInfinity)] public float Bend { get; init; } = 1f;

    public int Seed { get; init; }

    // --- [DRAWING]

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None) + new EffectNeeds { Images = Map.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding light = ColorEncoding.Linear(context.Working);
        Picture seen = input.Converted(context.Encoding, light);
        float scale = (float)Spacing.Pixels(context.Canvas) / Layers.Head.Map(static layer => layer.Spacing).IfNone(1f);
        Seq<HatchLayer> laid = Layers.Map(layer => layer with { Spacing = float.Max(1f, scale * layer.Spacing) }).Strict();
        float closest = laid.Fold(float.PositiveInfinity, static (held, layer) => float.Min(held, layer.Spacing));
        return from valid in Fault.Unless(
                   Layers.Count is >= 1 and <= imaging_hatch_most_layers && float.IsNormal(scale) && scale > 0f && float.IsFinite(closest), ImagingReason.Range,
                   (Layers.Count, Spacing))
               from map in Map.Traverse(context.Image).As()
               from lead in Form.Traverse(guides => guides.Led(seen, light, 0.5f * closest, context)).As()
               let drawn = new Picture.Filtered(seen, new HatchFilter(laid, context.Working.Linear(Ink), context.Working.Linear(Paper), context.Working) {
                   Hand = Hand, Lead = lead.IfNone(static () => new FormLead()), Following = Form.IsSome ? Following : 0f, Smoothing = 0.5d * closest, Contrast = Contrast, Toning = Toning, Seed = uint.CreateTruncating(Seed),
                   Relief = map.Map(frame => (Relief, Picture.Of(frame), Bend)),
               })
               select Some<EffectResult>(drawn.Converted(light, context.Encoding));
    }
}

public sealed record HatchFilter(Seq<HatchLayer> Layers, Vector4 Ink, Vector4 Paper, Gamut Working) : ImageFilter {
    [Description("Direction of the hand")] public Angle Hand { get; init; } = Angle.FromDegrees(45d);
    [Description("Share in which strokes turn along the form")][Range(0f, 1f)] public float Following { get; init; } = 1f;
    [Description("What the rows follow, stop at and move with")] public FormLead Lead { get; init; } = new();
    [Description("Pixels over which the form of the picture is averaged")] public double Smoothing { get; init; } = 1.5d;
    [Description("Share in which widths are set so that all layers together leave as much ink as the picture is dark")][Range(0f, 1f)] public float Toning { get; init; }
    [Description("Relief that moves the rows, and the pixels they move for its full slope")] public Option<(HatchRelief Kind, Picture Picture, float Bend)> Relief { get; init; }
    [Description("Least step of lightness or color taken for an outline where none is supplied, 0 to find none")][Range(0f, 1f)] public float Contrast { get; init; }
    [Description("Form the rows of each layer follow in place of the shared one, then its share of the tone in red and of its widths in green")]
    public Seq<(Option<Picture> Form, Option<Picture> Area)> Grounds { get; init; }
    [Description("Share of its distance a row can stray as it moves with the picture before it is laid again")][Range(0f, 1f)] public float Slack { get; init; } = 0.5f;
    public uint Seed { get; init; }
}
