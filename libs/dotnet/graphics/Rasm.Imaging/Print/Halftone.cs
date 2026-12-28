using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Halftone(
    [property: Description("Plates in print order with their inks and screens, and the paper")] PrintProcess Process,
    [property: Description("Distance between neighboring dots of the first plate")][property: Usual(0.005d, 0.08d)] ShortSideLength Size) : IEffect<Halftone> {
    private static readonly PaperSheet s_sheet = new(PaperSheet.Flat.Settings with { light = new Sheet_light { toward = Vector3.UnitZ, ambient = 1f } });

    public static Halftone Default { get; } = new(PrintProcess.BlackNewsprint, ShortSideLength.Create(PixelExtent.Reference.Share(8d)));
    public static Halftone Newsprint { get; } = Default with { Process = PrintProcess.Newsprint };
    public static Halftone Offset { get; } = Default with { Process = PrintProcess.Offset };
    public static Halftone Risograph { get; } = Default with {
        Process = PrintProcess.Risograph.EachPlate(static plate => plate with {
            screen = plate.screen with { ruling = 75f, lattice = screen_lattice_square, mark = screen_mark_round, grain = default },
        }),
    };
    public static Halftone ScreenPrint { get; } = Default with { Process = PrintProcess.ScreenPrint };

    [Description("Mark every plate prints in place of its own")]
    public Option<Screen_mark> Mark { get; init; }

    [Description("What the rows run along, in place of straight rows")]
    public Option<FormGuides> Form { get; init; }

    [Description("Times the grains of a screen push each other apart")]
    [Range(1, 32)] public int Rounds { get; init; } = 6;

    public static Halftone Lines { get; } = Default with { Mark = Some(screen_mark_line) };
    public static Halftone CrossedLines { get; } = Default with { Mark = Some(screen_mark_crossed_lines) };
    public static Halftone Stars { get; } = Default with { Mark = Some(screen_mark_star) };
    public static Halftone FormLines { get; } = Lines with { Form = Some(new FormGuides()) };

    [Description("Colors on white that take the place of the plates' own inks, first plate first")]
    public Seq<Unicolour> Inks { get; init; }

    [Description("Color of the sheet in place of the stock's own")]
    public Option<Unicolour> Paper { get; init; }

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context) => Printed(new Picture.Frame(), context).ToOption().Bind(static sheet => sheet.Reach);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Printed(input, context).Map(sheet => Some<EffectResult>(sheet.Proof.Converted(ColorMetadata.LinearSrgb.Encoding, context.Encoding)));

    private Fin<PrintedSheet> Printed(Picture input, EffectContext context) {
        float ruling = Process.Plates.Head.Map(static plate => plate.Settings.screen.ruling).IfNone(0f);
        float texel = PrintProcess.Inch / (ruling * (float)Size.Pixels(context.Canvas));
        PrintProcess marked = Mark.Fold(Process, static (held, mark) => held.EachPlate(plate => plate with { screen = plate.screen with { mark = mark } })).Colored(Inks);
        PrintProcess inked = Paper.Fold(marked, static (held, paper) => held.On(paper)).Faultless;
        return from plates in Process.Valid
               from valid in Fault.Unless(float.IsNormal(texel) && texel > 0f && Rounds is >= 1 and <= 32, ImagingReason.Range, (Size, ruling, Rounds))
               from sheet in Form.IfNone(static () => new FormGuides()).Lead(PrintedSheet.Of(input, context, texel, Form.IsSome ? inked.AlongForm() : inked,
                   s_sheet.Sized(context.Canvas.Point(Vector2.One) * texel)) with { Rounds = Rounds }, context)
               select sheet;
    }
}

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
