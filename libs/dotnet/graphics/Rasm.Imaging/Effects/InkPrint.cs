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

[Description("Fixed marks a print head sets one by one")]
public sealed record Rasterizing(Print_raster Marks, Plate_diffusion Diffusion);

public closed record Printing : ProceduralField {
    public sealed record InkFilms(Print_process Process) : Printing;

    public sealed record ScreenTile(Print_screen Screen, int Rounds, Option<PixelPass> Picture = default) : Printing;

    public sealed record ScreenTiles(Seq<PixelPass> Tiles) : Printing;

    public sealed record SeparationTable(Print_process Process) : Printing;

    public sealed record SheetRelief(Print_process Process, Paper_sheet Paper) : Printing;

    public sealed record LampTable(Print_illuminant Illumination) : Printing;

    public sealed record SheetMaterial(Sheet Print) : Printing {
        public (PixelPass Reflectance, PixelPass Relief, PixelPass Transmission) Planes(PixelExtent extent) {
            PixelPass whole = new PixelPass.Generated(extent, this);
            return (Plane(0), Plane(1), Plane(2));

            PixelPass Plane(int index) => new PixelPass.Generated(extent, new Slice(whole, index));
        }
    }

    public sealed record Sheet(PixelPass Picture, Print_process Process, Paper_sheet Paper, int Rounds) : Printing {
        public Option<Rasterizing> Raster { get; init; }
        public Option<PixelPass> Bends { get; init; }
        public Option<PixelPass> ScreenPicture { get; init; }
        public Option<PixelPass> Relief { get; init; }
        public Seq<Photocopier> Copies { get; init; }
        public Option<Scanned_sheet> Scan { get; init; }
        public Option<Print_illuminant> Illumination { get; init; }
    }
}

public sealed record InkPrint(
    [property: Description("Inks, plates with their screens, press and stock")] Print_process Process) : IEffect<InkPrint>, IDomains<InkPrint> {
    public static Seq<DomainRule<InkPrint>> Domains { get; } = [
        DomainRule.Of(static (InkPrint state) => state.Width, static _ => Scale.Length.Above(0d) with { Usual = Some((0.03d, 0.6d)) }),
        DomainRule.Of(static (InkPrint state) => state.Generations, static _ => Scale.Count.Above(0d) with { Usual = Some((1d, 8d)) }),
        DomainRule.Of(static (InkPrint state) => state.Relief, static _ => EffectFiles.Picture),
    ];

    // --- [PROCESSES]

    public static InkPrint Default { get; } = new(print_process_newsprint);
    public static InkPrint BlackNewsprint { get; } = Default with { Process = print_process_newsprint with { count = 1u } };
    public static InkPrint Offset { get; } = new(print_process_offset);
    public static InkPrint StochasticOffset { get; } = new(print_process_offset.Screened(static screen => screen with {
        ruling = 1270f,
        lattice = screen.lattice with { columns = 160u, aspect = 1f },
        grain = screen_grain_stochastic,
    }));
    public static InkPrint Risograph { get; } = Struck(print_process_risograph, print_raster_risograph, new Plate_diffusion { jitter = 0.35f, clustering = 0.35f, seed = 9u, sizes = 1u });
    public static InkPrint ScreenPrint { get; } = new(print_process_screen_print);
    public static InkPrint Letterpress { get; } = new(print_process_letterpress);
    public static InkPrint Linocut { get; } = new(print_process_linocut);
    public static InkPrint Woodblock { get; } = new(print_process_woodblock);
    public static InkPrint Engraving { get; } = new(print_process_engraving);
    public static InkPrint Mezzotint { get; } = new(print_process_mezzotint);
    public static InkPrint Thermal { get; } = Struck(print_process_thermal, print_raster_thermal, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint Facsimile { get; } = Struck(print_process_thermal, print_raster_facsimile, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint DotMatrix { get; } = Struck(print_process_dot_matrix, print_raster_dot_matrix, new Plate_diffusion { jitter = 0.1f, seed = 9u, sizes = 1u });
    public static InkPrint Photocopy { get; } = new(print_process_photocopy) { Copier = Some(photocopier_office) };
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

    private static InkPrint Struck(Print_process process, Print_raster marks, Plate_diffusion diffusion) => new(process) { Raster = Some(new Rasterizing(marks, diffusion)) };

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

    [Description("Measured light and fluorescent response of the inks in print order")]
    public Option<Print_illuminant> Illumination { get; init; }

    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("Print head that sets fixed marks in place of the plates' screens")]
    public Option<Rasterizing> Raster { get; init; }

    [Description("Image whose dark parts print first in every cell, in place of the drawn mark")]
    public Option<string> Picture { get; init; }

    [Description("Image of shifts the rows of a screen follow, across in red and down in green, in meters")]
    public Option<string> Bends { get; init; }

    [Description("Times the grains of a screen push each other apart")]
    [Range(1, 32)] public int Rounds { get; init; } = 6;

    public EffectNeeds Needs => Clock.Reseeding + new EffectNeeds { Images = Relief.ToSeq() + Picture.ToSeq() + Bends.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        PixelExtent canvas = context.Window.Map(static region => region.Extent).IfNone(context.Extent);
        double width = Width.Meters.ToDouble();
        float texel = (float)(width / canvas.Width);
        Paper_sheet sheet = Fitted ? Sheet with { size = new Vector2(canvas.Width, canvas.Height) * texel } : Sheet;
        ColorEncoding light = ColorMetadata.LinearSrgb.Encoding;
        return from valid in Fault.Unless(
                   width is > 0d and < double.PositiveInfinity && Generations >= 0 && Process.count is >= 1u and <= (uint)Print_limit.plates && Rounds is >= 1 and <= 32,
                   ImagingReason.Range, (width, Generations, Process.count, Rounds))
               from pattern in Picture.Traverse(context.Image).As()
               from bends in Bends.Traverse(context.Image).As()
               from relief in Relief.Traverse(context.Image).As()
               let printed = context.Field(new Printing.Sheet(
                   input.Converted(context.Encoding, light), Process with { texel_size = texel, seed = unchecked(Process.seed + Clock.At(context).Period) }, sheet, Rounds) {
                   Raster = Raster, Bends = bends.Map(static frame => PixelPass.Of(frame)),
                   ScreenPicture = pattern.Map(static frame => PixelPass.Of(frame)),
                   Relief = relief.Map(static frame => PixelPass.Of(frame)),
                   Copies = Copier.ToSeq().Bind(copier => toSeq(Range(0, Generations)).Map(copy => copier with { texel_size = texel, seed = unchecked(copier.seed + (uint)copy) })),
                   Scan = Scan.Map(scan => scan with { texel_size = texel, size = sheet.size, spine = scan.spine * sheet.size.X / scan.size.X }), Illumination = Illumination,
               })
               select Some<EffectResult>(printed.Converted(light, context.Encoding));
    }
}
