using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using UnitsNet;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HatchedDrawing(
    Seq<HatchLayer> Layers)
    : IEffect<HatchedDrawing>, IDomains<HatchedDrawing> {
    // --- [HANDS]

    public static HatchedDrawing Default { get; } = new([HatchLayer.Engraved, HatchLayer.EngravedCrossing]);
    public static HatchedDrawing AlongForm { get; } = Default with { Form = Some(new FormGuides()), Toning = 1f };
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

    [Usual(0.002d, 0.03d)] public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));

    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);

    public Option<FormGuides> Form { get; init; }

    [Range(0f, 1f)] public float Following { get; init; } = 1f;

    public Angle Hand { get; init; } = Angle.Zero;

    [Range(0f, 1f)] public float Contrast { get; init; }

    [Range(0f, 1f)] public float Toning { get; init; }

    public Option<string> Map { get; init; }

    public HatchRelief Relief { get; init; } = HatchRelief.Height;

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
    public Angle Hand { get; init; } = Angle.FromDegrees(45d);
    [Range(0f, 1f)] public float Following { get; init; } = 1f;
    public FormLead Lead { get; init; } = new();
    public double Smoothing { get; init; } = 1.5d;
    [Range(0f, 1f)] public float Toning { get; init; }
    public Option<(HatchRelief Kind, Picture Picture, float Bend)> Relief { get; init; }
    [Range(0f, 1f)] public float Contrast { get; init; }
    public Seq<(Option<Picture> Form, Option<Picture> Area)> Grounds { get; init; }
    [Range(0f, 1f)] public float Slack { get; init; } = 0.5f;
    public uint Seed { get; init; }
}
