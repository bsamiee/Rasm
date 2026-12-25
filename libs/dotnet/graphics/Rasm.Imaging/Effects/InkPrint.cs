using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How a plate breaks its tones into marks")]
public closed record Screening {
    [Description("Dots or lines that grow with the tone on a regular screen")]
    public sealed record Spots(Screen_spot Spot) : Screening {
        [Range(8, (int)Screen_tile.side)] public int Side { get; init; } = 64;

        [Description("Image whose dark parts print first in every cell, in place of the drawn dot")]
        public Option<string> Picture { get; init; }
    }

    [Description("Grains spread without a pattern")]
    public sealed record Grain(Screen_grain Grains) : Screening {
        [Range(8, (int)Screen_tile.side)] public int Side { get; init; } = (int)Screen_tile.side;

        [Description("Times the grains push each other apart")]
        [Range(1, 32)] public int Rounds { get; init; } = 6;
    }

    [Description("Fixed marks a print head sets one by one")]
    public sealed record Raster(Print_raster Marks, Plate_diffusion Diffusion) : Screening;
}

public closed record Printing : ProceduralField {
    public sealed record InkFilms(Print_process Process) : Printing;

    public sealed record ScreenTile(Screening Screen, Option<PixelPass> Picture = default) : Printing;

    public sealed record SeparationTable(Print_process Process) : Printing;

    public sealed record SheetRelief(Print_process Process, Paper_sheet Paper) : Printing;

    public sealed record Sheet(PixelPass Picture, Print_process Process, Screening Screen, Paper_sheet Paper) : Printing {
        public Option<PixelPass> ScreenPicture { get; init; }
        public Option<PixelPass> Relief { get; init; }
        public Seq<Photocopier> Copies { get; init; }
        public Option<Scanned_sheet> Scan { get; init; }
    }
}

public sealed record InkPrint(
    [property: Description("Inks, plates, press and stock")] Print_process Process,
    [property: Description("Marks the plates hold")] Screening Screen) : IEffect<InkPrint>, IDomains<InkPrint> {
    public static Seq<DomainRule<InkPrint>> Domains { get; } = [
        DomainRule.Of(static (InkPrint state) => state.Width, static _ => Scale.Length.Above(0d) with { Usual = Some((0.03d, 0.6d)) }),
        DomainRule.Of(static (InkPrint state) => state.Generations, static _ => Scale.Count.Above(0d) with { Usual = Some((1d, 8d)) }),
        DomainRule.Of(static (InkPrint state) => state.Relief, static _ => EffectFiles.Picture),
    ];

    // --- [PROCESSES]

    public static InkPrint Default { get; } = new(print_process_newsprint, new Screening.Spots(screen_spot_euclidean));
    public static InkPrint BlackNewsprint { get; } = Default with { Process = print_process_newsprint with { count = 1u } };
    public static InkPrint Offset { get; } = new(print_process_offset, new Screening.Spots(screen_spot_chain));
    public static InkPrint StochasticOffset { get; } = new(print_process_offset.Ruled(9.3f), new Screening.Grain(screen_grain_stochastic) { Side = 96 });
    public static InkPrint Risograph { get; } = new(print_process_risograph, new Screening.Raster(print_raster_risograph, new Plate_diffusion { jitter = 0.35f, clustering = 0.35f, seed = 9u }));
    public static InkPrint ScreenPrint { get; } = new(print_process_screen_print, new Screening.Spots(screen_spot_chain));
    public static InkPrint Letterpress { get; } = new(print_process_letterpress, new Screening.Spots(screen_spot_euclidean));
    public static InkPrint Linocut { get; } = new(print_process_linocut, new Screening.Spots(screen_spot_round));
    public static InkPrint Woodblock { get; } = new(print_process_woodblock, new Screening.Spots(screen_spot_round));
    public static InkPrint Engraving { get; } = new(print_process_engraving, new Screening.Spots(screen_spot_engraved));
    public static InkPrint Mezzotint { get; } = new(print_process_mezzotint, new Screening.Grain(screen_grain_mezzotint));
    public static InkPrint Thermal { get; } = Struck(print_process_thermal, print_raster_thermal);
    public static InkPrint Facsimile { get; } = Struck(print_process_thermal, print_raster_facsimile);
    public static InkPrint DotMatrix { get; } = Struck(print_process_dot_matrix, print_raster_dot_matrix);
    public static InkPrint Photocopy { get; } = new(print_process_photocopy, new Screening.Spots(screen_spot_round)) { Copier = Some(photocopier_office) };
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

    private static InkPrint Struck(Print_process process, Print_raster marks) => new(process, new Screening.Raster(marks, new Plate_diffusion { jitter = 0.1f, seed = 9u }));

    private static InkPrint On(Paper_sheet sheet) => Default with { Sheet = sheet, Width = UnitsNet.Length.FromMeters((decimal)sheet.size.X) };

    // --- [SETTINGS]

    [Description("Width of sheet the picture shows, smaller widths enlarging every dot, fiber and crease")]
    public UnitsNet.Length Width { get; init; } = UnitsNet.Length.FromMeters(0.1m);

    [Description("Folds, wear, age and light of the printed sheet")]
    public Paper_sheet Sheet { get; init; } = paper_sheet_flat;

    [Description("Gives the sheet the shape of the picture, off to keep its own size")]
    public bool Fitted { get; init; } = true;

    [Description("Image of the surface of the stock, its red channel holding heights in meters")]
    public Option<string> Relief { get; init; }

    [Description("Photocopier the original passes through before it is printed")]
    public Option<Photocopier> Copier { get; init; }

    [Description("Copies made one from another")]
    public int Generations { get; init; } = 1;

    [Description("Scanner that reads the printed sheet")]
    public Option<Scanned_sheet> Scan { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Option<string> ScreenPicture => Screen is Screening.Spots { Picture: var path } ? path : None;

    public EffectNeeds Needs => Clock.Reseeding + new EffectNeeds { Images = Relief.ToSeq() + ScreenPicture.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent);
        double width = Width.Meters.ToDouble();
        float texel = (float)(width / canvas.Width);
        Paper_sheet sheet = Fitted ? Sheet with { size = new Vector2(canvas.Width, canvas.Height) * texel } : Sheet;
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        return from valid in Fault.Unless(
                   width is > 0d and < double.PositiveInfinity && Generations >= 0 && Process.count is >= 1u and <= (uint)Print_limit.plates,
                   ImagingReason.Range, (width, Generations, Process.count))
               from pattern in ScreenPicture.Traverse(context.Image).As()
               from relief in Relief.Traverse(context.Image).As()
               let printed = context.Field(new Printing.Sheet(
                   input.Converted(context.Encoding, light), Process with { texel_size = texel, seed = unchecked(Process.seed + Clock.At(context).Period) }, Screen, sheet) {
                   ScreenPicture = pattern.Map(static frame => PixelPass.Of(frame)),
                   Relief = relief.Map(static frame => PixelPass.Of(frame)),
                   Copies = Copier.ToSeq().Bind(copier => toSeq(Range(0, Generations)).Map(copy => copier with { texel_size = texel, seed = unchecked(copier.seed + (uint)copy) })),
                   Scan = Scan.Map(scan => scan with { texel_size = texel, size = sheet.size, spine = scan.spine * sheet.size.X / scan.size.X }),
               })
               select Some<EffectResult>(printed.Converted(light, context.Encoding));
    }
}
