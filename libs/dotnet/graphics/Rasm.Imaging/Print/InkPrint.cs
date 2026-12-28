using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record InkPrint(
    PrintProof Print) : IEffect<InkPrint>, IDomains<InkPrint> {
    public static Seq<DomainRule<InkPrint>> Domains { get; } = [
        DomainRule.Of(static (InkPrint state) => state.Toner, static state => (Copiers.Map(static copier => copier.Value) + state.Toner.ToSeq()).Distinct()),
        DomainRule.Of(static (InkPrint state) => state.Relief, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.ScreenPicture, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Dryness, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Bends, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Artwork, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Back, static _ => EffectFiles.Picture),
    ];

    // --- [LOOKS]

    public static InkPrint Default { get; } = new(PrintProof.Newsprint);
    public static InkPrint BlackNewsprint { get; } = new(PrintProof.BlackNewsprint);
    public static InkPrint AlongForm { get; } = Default with { Form = Some(new FormGuides()) };

    public static Seq<EffectLook<InkPrint>> Looks => [
        .. Shown("print", PrintProof.Presets, static title => title, static print => new(print)),
        .. Shown("sheet", WholeSheet.Presets.Filter(static sheet => sheet.Value != WholeSheet.Flat), static title => $"{title} sheet", static sheet => Default with { Print = Default.Print with { Sheet = sheet } }),
        new("form-newsprint", AlongForm) { Caption = "Newsprint along form" },
        .. Shown("form", PrintScreen.Presets.Filter(static screen => screen.Value.Layout is ScreenLayout.Form), static title => title,
            static screen => new(PrintProof.BlackNewsprint.EachPlate(plate => plate with { Screen = screen })) { Form = Some(new FormGuides()) }),
        .. Shown("glass", Scan.Presets, static title => $"{title} scan", static scan => Taken(new SheetCapture.Scanned(new ScannedPicture { Scan = scan, Keys = [] }))),
        .. Shown("scan", ScannedPicture.Presets.Filter(static scan => scan.Value.Copier.IsNone), static title => title, static scan => Taken(new SheetCapture.Scanned(scan))),
        .. Shown("copy", Copiers, static title => title, static copy => new(PrintProof.Photocopy) { Toner = Some(copy) }),
        .. Shown("photograph", PagePhotograph.Presets, static title => $"{title} photograph", static camera => Taken(new SheetCapture.Photographed(camera))),
    ];

    private static Seq<EffectLook<InkPrint>> Shown<T>(string group, Seq<Preset<T>> presets, Func<string, string> title, Func<T, InkPrint> print) where T : notnull
        => presets.Map(preset => new EffectLook<InkPrint>($"{group}-{preset.Key}", print(preset.Value)) { Caption = title(preset.Title) });

    private static InkPrint Taken(SheetCapture capture) => Default with { Capture = Some(capture) };

    private static Seq<Preset<ScannedPicture>> Copiers => ScannedPicture.Presets.Filter(static scan => scan.Value.Copier.IsSome);

    // --- [SETTINGS]

    [Range(0.0001d, 100d)][Usual(0.05d, 1.2d)] public Option<UnitsNet.Length> Width { get; init; }

    public bool Fitted { get; init; } = true;

    public Option<string> Relief { get; init; }

    public Option<string> Back { get; init; }

    public Option<ScannedPicture> Original { get; init; }

    public Option<ScannedPicture> Toner { get; init; }

    public Option<SheetCapture> Capture { get; init; }

    [Range(0, int.MaxValue)] public int Impression { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    // --- [SCREENS]

    public Option<FormGuides> Form { get; init; }

    public Option<string> ScreenPicture { get; init; }

    public bool ObjectScreens { get; init; }

    public Option<string> Dryness { get; init; }

    public Option<string> Bends { get; init; }

    public Option<string> Artwork { get; init; }

    // --- [PRINTING]

    public EffectNeeds Needs
        => Clock.Reseeding + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None)
            + new EffectNeeds { Guides = ObjectScreens ? [PlaneRole.ObjectId] : [], Images = Relief.ToSeq() + Dryness.ToSeq() + ScreenPicture.ToSeq() + Bends.ToSeq() + Artwork.ToSeq() + Back.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context)
        => Original.IsNone && Capture.IsNone ? Printed(new Picture.Frame(), context).ToOption().Bind(sheet => sheet.Reach(context)) : None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Printed(input, context).Map(sheet => Some<EffectResult>(
            Capture.Match(Some: sheet.Captured, None: () => sheet.Proof).Converted(ColorEncoding.LinearSrgb, context.Encoding)));

    public Fin<PrintedSheet> Printed(Picture input, EffectContext context) {
        double width = (Width || context.PrintWidth).IfNone(Print.Sheet.Paper.SizeWidth).Meters.ToDouble();
        float texel = (float)(width / context.Canvas.Width);
        Vector2 whole = context.Canvas.Point(Vector2.One) * texel;
        PrintProof followed = Form.IsSome ? Print.AlongForm() : Print;
        PrintProof print = Fitted ? followed with { Sheet = followed.Sheet.Sized(UnitsNet.Length.FromMeters(whole.X), UnitsNet.Length.FromMeters(whole.Y)) } : followed;
        (_, NodaTime.Duration time, uint period) = Clock.At(context);
        uint impression = unchecked((uint)Impression + period);
        return from valid in Fault.Unless(width is > 0d and < double.PositiveInfinity, ImagingReason.Range, width)
               from objects in ObjectScreens ? context.Required(PlaneRole.ObjectId).Map(Some) : Option<Picture>.None
               from dryness in Dryness.Traverse(context.Image).As()
               let fields = new PlateFields {
                   Choice = objects.Map(static picture => Field.Of(Some(picture), Sampling.Nearest).X),
                   Dryness = dryness.Map(frame => Field.Of(Some(Laid(frame))).X),
               }
               from pattern in ScreenPicture.Traverse(context.Image).As()
               from bends in Bends.Traverse(context.Image).As()
               from relief in Relief.Traverse(context.Image).As()
               from artwork in Artwork.Traverse(context.Image).As()
               from back in Back.Traverse(context.Image).As()
               let sheet = PrintedSheet.Of(input, context, texel, print)
               let original = Original.Fold(sheet.Picture, (held, glass) => Passed(glass, held, sheet))
               from led in Form.IfNone(static () => new FormGuides()).Lead(sheet with {
                   Picture = original,
                   Impression = impression,
                   Time = time,
                   Fields = objects.IsSome || dryness.IsSome ? print.Plates.Map(_ => fields).Strict() : [],
                   Toner = Toner.Map(glass => Passed(glass, original, sheet)),
                   ScreenPicture = pattern.Map(static frame => Picture.Of(frame)),
                   Bends = bends.Map(Laid),
                   Artwork = artwork.Map(Laid).ToSeq(),
                   Relief = relief.Map(Laid),
                   Back = back.Map(frame => new PrintedSheet(Lit(FormGuides.Whole(frame, context)), context.Canvas, whole, print)),
               }, context)
               select led;

        Picture Laid(PixelFrame frame) => FormGuides.Laid(frame, context);

        Picture Passed(ScannedPicture glass, Picture picture, PrintedSheet sheet) => new SheetCapture.Scanned(glass).Of(picture, sheet.Pixels, sheet.Size, impression);

        static Picture Lit(Picture picture) => picture.Content.Encoding.Fold(picture, static (held, stated) => held.Converted(stated, ColorEncoding.LinearSrgb));
    }
}
