using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Halftone(
    [property: Description("Plates in print order with their inks and screens, and the paper")] PrintProof Print,
    [property: Description("Distance between neighboring dots of the first plate")][property: Usual(0.005d, 0.08d)] ShortSideLength Size) : IEffect<Halftone>, IDomains<Halftone> {
    private static readonly float s_inch = (float)Length.FromInches(1m).Meters;

    public static Seq<DomainRule<Halftone>> Domains { get; } = [
        DomainRule.Of(static (Halftone state) => state.Print, static state => PrintProof.Presets.Offered(state.Print)),
        DomainRule.Of(static (Halftone state) => state.Mark, static state => ScreenMark.Presets.Offered(state.Mark.ToSeq())),
    ];

    public static Halftone Default { get; } = new(PrintProof.BlackNewsprint, ShortSideLength.Create(PixelExtent.Reference.Share(8d)));

    [Description("The inks of each press that prints from a screen, then each mark a screen can have")]
    public static Seq<EffectLook<Halftone>> Looks => [
        .. PrintProof.Presets.Filter(static print => print.Value.Plates.ForAll(static plate => plate.Screen is { Ruling: > 0f, Grain.Dot: 0f }))
            .Map(static print => new EffectLook<Halftone>($"print-{print.Key}", Default with { Print = print.Value }) { Caption = print.Title }),
        new("print-risograph", Default with { Print = PrintProof.Risograph.EachPlate(static plate => plate with { Screen = PrintScreen.Newsprint with { Mark = ScreenMark.Round } }) }) { Caption = "Risograph" },
        .. ScreenMark.Presets.Map(static mark => new EffectLook<Halftone>($"mark-{mark.Key}", Default with { Mark = Some(mark.Value) }) { Caption = mark.Title }),
        new("form-lines", Default with { Mark = Some(ScreenMark.Line), Form = Some(new FormGuides()) }) { Caption = "Lines along form" },
    ];

    [Description("Mark every plate prints in place of its own")]
    public Option<ScreenMark> Mark { get; init; }

    [Description("What the rows run along, in place of straight rows")]
    public Option<FormGuides> Form { get; init; }

    [Description("Colors on white that take the place of the plates' own inks, first plate first")]
    public Seq<Unicolour> Inks { get; init; }

    [Description("Color of the sheet in place of the stock's own")]
    public Option<Unicolour> Paper { get; init; }

    public EffectNeeds Needs => Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context) => Printed(new Picture.Frame(), context).ToOption().Bind(static sheet => sheet.Reach);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Printed(input, context).Map(sheet => Some<EffectResult>(sheet.Proof.Converted(ColorEncoding.LinearSrgb, context.Encoding)));

    private Fin<PrintedSheet> Printed(Picture input, EffectContext context) {
        float ruling = Print.Plates.Head.Map(static plate => plate.Screen.Ruling).IfNone(0f);
        float texel = s_inch / (ruling * (float)Size.Pixels(context.Canvas));
        Vector2 whole = context.Canvas.Point(Vector2.One) * texel;
        PrintProof marked = Mark.Fold(Print, static (held, mark) => held.EachPlate(plate => plate with { Screen = plate.Screen with { Mark = mark } })).Colored(Inks);
        PrintProof inked = Paper.Fold(marked, static (held, paper) => held.On(paper)).Faultless;
        PrintProof followed = Form.IsSome ? inked.AlongForm() : inked;
        return from valid in Fault.Unless(float.IsNormal(texel) && texel > 0f, ImagingReason.Range, (Size, ruling))
               let print = followed with {
                   Head = new(),
                   Sheet = WholeSheet.Flat with {
                       Paper = WholeSheet.Flat.Paper with { SizeWidth = Length.FromMeters(whole.X), SizeHeight = Length.FromMeters(whole.Y), Light = new() { TowardNear = 1f, Ambient = 1f } },
                   },
               }
               from sheet in Form.IfNone(static () => new FormGuides()).Lead(PrintedSheet.Of(input, context, texel, print), context)
               select sheet;
    }
}
