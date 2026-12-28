using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record InkPrint(
    [property: Description("Plates in print order with their inks, screens and press units, and the paper")] PrintProcess Process) : IEffect<InkPrint>, IDomains<InkPrint> {
    public static Seq<DomainRule<InkPrint>> Domains { get; } = [
        DomainRule.Of(static (InkPrint state) => state.Relief, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.ScreenPicture, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Bends, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Artwork, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Back, static _ => EffectFiles.Picture),
    ];

    // --- [PROCESSES]

    public static InkPrint Default { get; } = new(PrintProcess.Newsprint);
    public static InkPrint BlackNewsprint { get; } = Default with { Process = PrintProcess.BlackNewsprint };
    public static InkPrint Offset { get; } = new(PrintProcess.Offset);
    public static InkPrint StochasticOffset { get; } = new(PrintProcess.Offset.EachPlate(static plate => plate with {
        screen = plate.screen with { ruling = 1270f, lattice = plate.screen.lattice with { columns = 160u, aspect = 1f }, grain = screen_grain_stochastic },
    }));
    public static InkPrint Risograph { get; } = Struck(PrintProcess.Risograph, print_raster_risograph, new Plate_diffusion { jitter = 0.35f, clustering = 0.35f, seed = 9u, sizes = 1u });
    public static InkPrint ScreenPrint { get; } = new(PrintProcess.ScreenPrint);
    public static InkPrint ScreenPrintOnDark { get; } = new(PrintProcess.ScreenPrintOnDark);
    public static InkPrint Letterpress { get; } = new(PrintProcess.Letterpress);
    public static InkPrint Linocut { get; } = new(PrintProcess.Linocut);
    public static InkPrint Woodblock { get; } = new(PrintProcess.Woodblock);
    public static InkPrint Engraving { get; } = new(PrintProcess.Engraving);
    public static InkPrint Mezzotint { get; } = new(PrintProcess.Mezzotint);
    public static InkPrint Thermal { get; } = Struck(PrintProcess.Thermal, print_raster_thermal, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint Facsimile { get; } = Struck(PrintProcess.Thermal, print_raster_facsimile, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint DotMatrix { get; } = Struck(PrintProcess.DotMatrix, print_raster_dot_matrix, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint Photocopy { get; } = new(PrintProcess.Photocopy) { Copier = Some(SheetCapture.OfficeCopy) };
    public static InkPrint WornPhotocopy { get; } = Photocopy with { Copier = Some(SheetCapture.WornCopies) };

    // --- [FORM]

    public static InkPrint AlongForm { get; } = Default with { Form = Some(new FormGuides()) };
    public static InkPrint EngravedAlongForm { get; } = Engraving with { Form = Some(new FormGuides()) };

    // --- [SHEETS]

    public static InkPrint Folded { get; } = Default with { Sheet = PaperSheet.Folded };
    public static InkPrint Crumpled { get; } = Default with { Sheet = PaperSheet.Crumpled };
    public static InkPrint Torn { get; } = Default with { Sheet = PaperSheet.Torn };
    public static InkPrint Burned { get; } = Default with { Sheet = PaperSheet.Burned };
    public static InkPrint Aged { get; } = Default with { Sheet = PaperSheet.Aged };
    public static InkPrint Pasted { get; } = Default with { Sheet = PaperSheet.Pasted };
    public static InkPrint Corrugated { get; } = Default with { Sheet = PaperSheet.Corrugated };
    public static InkPrint FreshlyPasted { get; } = Default with { Sheet = PaperSheet.FreshlyPasted };
    public static InkPrint RainedOn { get; } = Default with { Sheet = PaperSheet.RainedOn };
    public static InkPrint DogEared { get; } = Default with { Sheet = PaperSheet.DogEared };
    public static InkPrint PlateMarked { get; } = Engraving with { Sheet = PaperSheet.Intaglio };

    // --- [CAPTURES]

    public static InkPrint FlatbedScan { get; } = Default with { Capture = Some(SheetCapture.Flatbed) };
    public static InkPrint BookScan { get; } = Default with { Capture = Some(SheetCapture.BookScan) };
    public static InkPrint DraggedScan { get; } = Default with { Capture = Some(SheetCapture.DraggedScan) };
    public static InkPrint OpenLidScan { get; } = Default with { Capture = Some(SheetCapture.OpenLid) };
    public static InkPrint HandMovedScan { get; } = Default with { Capture = Some(SheetCapture.MovedByHand) };
    public static InkPrint BookPhotograph { get; } = Default with { Capture = Some(SheetCapture.BookPhotograph) };
    public static InkPrint SheetPhotograph { get; } = Default with { Capture = Some(SheetCapture.SheetPhotograph) };

    private static InkPrint Struck(PrintProcess process, Print_raster marks, Plate_diffusion diffusion) => new(process) { Raster = Some(new Rasterizing(marks, diffusion)) };

    // --- [SETTINGS]

    [Description("Width of the whole picture on paper, in place of the size it is printed at. Smaller widths enlarge every dot, fiber and crease")]
    public Option<UnitsNet.Length> Width { get; init; }

    [Description("Folds, rips, wear, age and light of the printed sheet")]
    public PaperSheet Sheet { get; init; } = PaperSheet.Flat;

    [Description("Gives the sheet the shape of the picture, off to keep its own size")]
    public bool Fitted { get; init; } = true;

    [Description("Image of the surface of the whole sheet, its red channel holding heights in meters")]
    public Option<string> Relief { get; init; }

    [Description("Image printed on the back in the same inks, as it is seen with the sheet turned over. It shows through a thin stock")]
    public Option<string> Back { get; init; }

    [Description("Photocopier the original passes through before it is printed")]
    public Option<SheetCapture.Copied> Copier { get; init; }

    [Description("Scanner, camera or copier the printed sheet goes to")]
    public Option<SheetCapture> Capture { get; init; }

    [Description("Lamp the printed sheet hangs under, daylight where left out")]
    public Viewing_lamp Lamp { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    // --- [SCREENS]

    [Description("What the rows of every screen run along, in place of straight rows")]
    public Option<FormGuides> Form { get; init; }

    [Description("Print head that sets fixed marks in place of the plates' screens")]
    public Option<Rasterizing> Raster { get; init; }

    [Description("Image whose dark parts print first in every cell, in place of the drawn mark")]
    public Option<string> ScreenPicture { get; init; }

    [Description("Image of shifts that push the rows of a straight screen aside, across in red and down in green, in meters")]
    public Option<string> Bends { get; init; }

    [Description("Image whose four channels print the plates that take artwork, as a varnish, a foil or a die does")]
    public Option<string> Artwork { get; init; }

    // --- [PRINTING]

    public EffectNeeds Needs
        => Clock.Reseeding + Form.Map(static guides => guides.Needs).IfNone(EffectNeeds.None)
            + new EffectNeeds { Images = Relief.ToSeq() + ScreenPicture.ToSeq() + Bends.ToSeq() + Artwork.ToSeq() + Back.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context)
        => Copier.IsNone && Capture.IsNone ? Printed(new Picture.Frame(), context).ToOption().Bind(static sheet => sheet.Reach) : None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Printed(input, context).Map(sheet => Some<EffectResult>(
            Capture.Match(Some: sheet.Captured, None: () => sheet.Proof).Converted(ColorEncoding.LinearSrgb, context.Encoding)));

    public Fin<PrintedSheet> Printed(Picture input, EffectContext context) {
        double width = (Width || context.PrintWidth).Map(static across => across.Meters.ToDouble()).IfNone(Sheet.Settings.size.X);
        float texel = (float)(width / context.Canvas.Width);
        PrintProcess process = (Form.IsSome ? Process.AlongForm() : Process) with { Draws = Process.Draws.After(Clock.At(context).Period) };
        PaperSheet paper = Fitted ? Sheet.Sized(context.Canvas.Point(Vector2.One) * texel) : Sheet;
        return from plates in Process.Valid
               from valid in Fault.Unless(width is > 0d and < double.PositiveInfinity, ImagingReason.Range, width)
               from pattern in ScreenPicture.Traverse(context.Image).As()
               from bends in Bends.Traverse(context.Image).As()
               from relief in Relief.Traverse(context.Image).As()
               from artwork in Artwork.Traverse(context.Image).As()
               from back in Back.Traverse(context.Image).As()
               let original = PrintedSheet.Of(input, context, texel, process, paper)
               from sheet in Form.IfNone(static () => new FormGuides()).Lead(original with {
                   Picture = Copier.Fold(original.Picture, (held, copier) => copier.Of(held, original.Pixels, original.Size)),
                   Raster = Raster,
                   Lamp = Lamp,
                   ScreenPicture = pattern.Map(static frame => Picture.Of(frame)),
                   Bends = bends.Map(Laid),
                   Artwork = artwork.Map(Laid).ToSeq(),
                   Relief = relief.Map(Laid),
                   Back = back.Map(frame => new PrintedSheet(Lit(FormGuides.Whole(frame, context)), context.Canvas, context.Canvas.Point(Vector2.One) * texel, process, paper)),
               }, context)
               select sheet;

        Picture Laid(PixelFrame frame) => FormGuides.Laid(frame, context);

        static Picture Lit(Picture picture) => picture.Content.Encoding.Fold(picture, static (held, stated) => held.Converted(stated, ColorEncoding.LinearSrgb));
    }
}
