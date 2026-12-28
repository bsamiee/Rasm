using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record InkPrint(
    [property: Description("Plates in print order with their inks, screens and press units, and the paper")] PrintProcess Process) : IEffect<InkPrint>, IDomains<InkPrint> {
    public static Seq<DomainRule<InkPrint>> Domains { get; } = [
        DomainRule.Of(static (InkPrint state) => state.Generations, static _ => Scale.Count.Above(0d) with { Usual = Some((1d, 8d)) }),
        DomainRule.Of(static (InkPrint state) => state.Relief, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.ScreenPicture, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Bends, static _ => EffectFiles.Picture),
        DomainRule.Of(static (InkPrint state) => state.Artwork, static _ => EffectFiles.Picture),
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
    public static InkPrint Photocopy { get; } = new(PrintProcess.Photocopy) { Copier = Some(photocopier_office) };
    public static InkPrint WornPhotocopy { get; } = Photocopy with { Copier = Some(photocopier_worn), Generations = 3 };

    // --- [SHEETS]

    public static InkPrint Folded { get; } = On(paper_sheet_folded);
    public static InkPrint Crumpled { get; } = On(paper_sheet_crumpled);
    public static InkPrint Torn { get; } = On(paper_sheet_torn);
    public static InkPrint Burned { get; } = On(paper_sheet_burned);
    public static InkPrint Aged { get; } = On(paper_sheet_aged);
    public static InkPrint Pasted { get; } = On(paper_sheet_pasted);
    public static InkPrint Corrugated { get; } = On(paper_sheet_corrugated);

    // --- [SCANS]

    public static InkPrint FlatbedScan { get; } = On(paper_sheet_flat) with { Scan = Some(scanned_sheet_flatbed) };
    public static InkPrint BookScan { get; } = On(paper_sheet_flat) with { Scan = Some(scanned_sheet_book) };
    public static InkPrint DraggedScan { get; } = On(paper_sheet_flat) with { Scan = Some(scanned_sheet_dragged) };

    private static InkPrint Struck(PrintProcess process, Print_raster marks, Plate_diffusion diffusion) => new(process) { Raster = Some(new Rasterizing(marks, diffusion)) };

    private static InkPrint On(Paper_sheet sheet) => Default with { Sheet = sheet };

    // --- [SETTINGS]

    [Description("Width of the whole picture on paper, in place of the size it is printed at. Smaller widths enlarge every dot, fiber and crease")]
    public Option<UnitsNet.Length> Width { get; init; }

    [Description("Folds, wear, age and light of the printed sheet")]
    public Paper_sheet Sheet { get; init; } = paper_sheet_flat;

    [Description("Gives the sheet the shape of the picture, off to keep its own size")]
    public bool Fitted { get; init; } = true;

    [Description("Image of the surface of the whole sheet, its red channel holding heights in meters")]
    public Option<string> Relief { get; init; }

    [Description("Photocopier the original passes through before it is printed")]
    public Option<Photocopier> Copier { get; init; }

    [Description("Copies made one from another")]
    public int Generations { get; init; } = 1;

    [Description("Scanner that reads the printed sheet")]
    public Option<Scanned_sheet> Scan { get; init; }

    [Description("Lamp the printed sheet hangs under, daylight where left out")]
    public Viewing_lamp Lamp { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("Print head that sets fixed marks in place of the plates' screens")]
    public Option<Rasterizing> Raster { get; init; }

    [Description("Image whose dark parts print first in every cell, in place of the drawn mark")]
    public Option<string> ScreenPicture { get; init; }

    [Description("Image of shifts the rows of a screen follow, across in red and down in green, in meters")]
    public Option<string> Bends { get; init; }

    [Description("Image whose four channels print the plates that take artwork, as a varnish, a foil or a die does")]
    public Option<string> Artwork { get; init; }

    [Description("Times the grains of a screen push each other apart")]
    [Range(1, 32)] public int Rounds { get; init; } = 6;

    public EffectNeeds Needs => Clock.Reseeding + new EffectNeeds { Images = Relief.ToSeq() + ScreenPicture.ToSeq() + Bends.ToSeq() + Artwork.ToSeq() };

    public Fin<PrintedSheet> Printed(Picture input, EffectContext context) {
        PixelExtent canvas = context.Canvas;
        double width = (Width || context.PrintWidth).Map(static across => across.Meters.ToDouble()).IfNone(Sheet.size.X);
        float texel = (float)(width / canvas.Width);
        Paper_sheet sheet = Fitted ? Sheet with { size = new Vector2(canvas.Width, canvas.Height) * texel } : Sheet;
        return from plates in Process.Valid
               from valid in Fault.Unless(width is > 0d and < double.PositiveInfinity && Generations >= 0 && Rounds is >= 1 and <= 32, ImagingReason.Range, (width, Generations, Rounds))
               from pattern in ScreenPicture.Traverse(context.Image).As()
               from bends in Bends.Traverse(context.Image).As()
               from relief in Relief.Traverse(context.Image).As()
               from artwork in Artwork.Traverse(context.Image).As()
               select new PrintedSheet(input.Converted(context.Encoding, ColorMetadata.LinearSrgb.Encoding), Process with { Draws = Process.Draws.After(Clock.At(context).Period) },
                   sheet, context.Extent, texel) {
                   Window = context.Window, Rounds = Rounds, Raster = Raster,
                   Bends = bends.Map(Shown), Artwork = artwork.Map(Shown).ToSeq(),
                   ScreenPicture = pattern.Map(static frame => Picture.Of(frame)),
                   Relief = relief.Map(Shown),
                   Copies = Copier.ToSeq().Bind(copier => toSeq(Range(0, Generations)).Map(copy => copier with { texel_size = texel, seed = unchecked(copier.seed + (uint)copy) })),
                   Scan = Scan.Map(scan => scan with { texel_size = texel, size = sheet.size, spine = scan.spine * sheet.size.X / scan.size.X }), Lamp = Lamp,
               };

        Picture Shown(PixelFrame frame) {
            Picture whole = frame.Extent == canvas ? Picture.Of(frame) : new Picture.Filtered(Picture.Of(frame), new ImageFilter.Scale(canvas, Sampling.Linear));
            return context.Window.Map(held => new Rectangle(held.Origin, new Size(context.Extent.Width, context.Extent.Height)))
                .Fold(whole, static (picture, window) => new Picture.Filtered(picture, new ImageFilter.Crop(window)));
        }
    }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Printed(input, context).Map(sheet => Some<EffectResult>(sheet.Proof.Converted(ColorMetadata.LinearSrgb.Encoding, context.Encoding)));
}
