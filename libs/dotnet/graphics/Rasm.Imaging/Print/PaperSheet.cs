using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaperRip(
    [property: Description("Points of the line the rip was drawn along, in meters from the middle of the sheet")] Seq<Vector2> Path,
    [property: Description("What the rip does and how the fibers turn it. Its points are counted from the path")] Paper_rip Settings);

public sealed record PaperSheet(
    [property: Description("Size, wear, age and light of the sheet. Its rows are counted from the ones below")] Paper_sheet Settings) {
    public static PaperSheet Flat { get; } = new(Paper_sheet_flat);
    public static PaperSheet Folded { get; } = new(Paper_sheet_folded) { Folds = toSeq(Whole_sheet_folded_folds), Waves = toSeq(Whole_sheet_folded_waves) };
    public static PaperSheet Crumpled { get; } = new(Paper_sheet_crumpled) { Waves = toSeq(Whole_sheet_crumpled_waves) };
    public static PaperSheet Torn { get; } = new(Paper_sheet_torn) {
        Rips = [new PaperRip(toSeq(Whole_sheet_torn_points).Map(static point => point.place).Strict(), Whole_sheet_torn_rips[0])], Waves = toSeq(Whole_sheet_torn_waves),
    };
    public static PaperSheet Burned { get; } = new(Paper_sheet_burned) { Waves = toSeq(Whole_sheet_burned_waves) };
    public static PaperSheet Aged { get; } = new(Paper_sheet_aged) { Folds = toSeq(Whole_sheet_aged_folds), Waves = toSeq(Whole_sheet_aged_waves), Marks = toSeq(Whole_sheet_aged_marks) };
    public static PaperSheet Pasted { get; } = new(Paper_sheet_pasted) { Waves = toSeq(Whole_sheet_pasted_waves), Marks = toSeq(Whole_sheet_pasted_marks) };
    public static PaperSheet FreshlyPasted { get; } = new(Paper_sheet_freshly_pasted) { Waves = toSeq(Whole_sheet_freshly_pasted_waves), Marks = toSeq(Whole_sheet_freshly_pasted_marks) };
    public static PaperSheet Corrugated { get; } = new(Paper_sheet_corrugated) { Waves = toSeq(Whole_sheet_corrugated_waves) };
    public static PaperSheet RainedOn { get; } = new(Paper_sheet_rained_on) {
        Folds = toSeq(Whole_sheet_rained_on_folds), Waves = toSeq(Whole_sheet_rained_on_waves), Marks = toSeq(Whole_sheet_rained_on_marks),
    };
    public static PaperSheet Intaglio { get; } = new(Paper_sheet_intaglio);
    public static PaperSheet DogEared { get; } = new(Paper_sheet_dog_eared) { Curls = toSeq(Whole_sheet_dog_eared_curls) };

    [Description("Creases in the order of folding, so a later one crosses an earlier one as a hill on one side and a valley on the other")]
    public Seq<Sheet_crease> Folds { get; init; }

    [Description("Corners and edges that lift or lie back over the sheet")]
    public Seq<Paper_curl> Curls { get; init; }

    public Seq<PaperRip> Rips { get; init; }

    [Description("Tape, staples, pins and paste. A rip ends at one")]
    public Seq<Paper_fastener> Fasteners { get; init; }

    [Description("Swells, wrinkles, cockle and flutes")]
    public Seq<Paper_waves> Waves { get; init; }

    [Description("Stains, drops, runs, pleats, ridges, bubbles and specks, in the order they came to the sheet")]
    public Seq<Paper_marks> Marks { get; init; }

    [Description("The same sheet cut to another size. Folds, rips and fasteners keep their place on it, and their radii, widths and heights stay as they are")]
    public PaperSheet Sized(Vector2 size) {
        Vector2 scale = size / Settings.size;
        return this with {
            Settings = Settings with {
                size = size,
                plate_mark = Settings.plate_mark with { center = Settings.plate_mark.center * scale, size = Settings.plate_mark.size * scale },
                burn = Settings.burn with { center = Settings.burn.center * scale },
            },
            Folds = Folds.Map(fold => fold with { from = fold.from * scale, to = fold.to * scale }).Strict(),
            Curls = Curls.Map(curl => curl with { from = curl.from * scale, to = curl.to * scale }).Strict(),
            Rips = Rips.Map(rip => rip with { Path = rip.Path.Map(point => point * scale).Strict() }).Strict(),
            Fasteners = Fasteners.Map(fastener => fastener with { center = fastener.center * scale }).Strict(),
        };
    }

    internal bool Level => Folds.IsEmpty && Curls.IsEmpty && Rips.IsEmpty && Fasteners.IsEmpty && Marks.ForAll(static mark => mark.carrying is 0f) && Settings.crushing.count is 0u;
}

[Description("What is done with a printed sheet, or with any picture on paper")]
public closed record SheetCapture {
    public sealed record Scanned(Imaging_scan Scanner) : SheetCapture {
        [Description("Ways the sheet was moved by hand while the lamp traveled, down the scan")]
        public Seq<Scan_key> Moves { get; init; }
    }

    [Description("Seen by a phone or a camera over the page, an open book included")]
    public sealed record Photographed(Imaging_page_photograph Camera) : SheetCapture;

    public sealed record Copied(
        Photocopier Machine,
        [property: Description("Copies made one from another")][property: Range(1, 64), Usual(1d, 8d)] int Copies = 1) : SheetCapture;

    public static SheetCapture Flatbed { get; } = new Scanned(Imaging_scan_flatbed);
    public static SheetCapture OpenLid { get; } = new Scanned(Imaging_scan_open_lid);
    public static SheetCapture BookScan { get; } = new Scanned(Imaging_scan_book);
    public static SheetCapture DraggedScan { get; } = new Scanned(Imaging_scan_dragged);
    public static SheetCapture MovedByHand { get; } = new Scanned(Imaging_scan_flatbed) { Moves = toSeq(Scanned_picture_moved_by_hand_keys) };
    public static SheetCapture BookPhotograph { get; } = new Photographed(Imaging_page_photograph_book);
    public static SheetCapture SheetPhotograph { get; } = new Photographed(Imaging_page_photograph_sheet);
    public static Copied OfficeCopy { get; } = new(Photocopier_office);
    public static Copied WornCopies { get; } = new(Photocopier_worn, 3);

    [Description("The capture of a picture that holds what the paper turns back in linear light. The size is that of the paper in meters, and the relief holds its height and slope")]
    public Picture Of(Picture reflectance, PixelExtent pixels, Vector2 size, Option<Picture> relief = default)
        => new Picture.Generated(pixels, new Printing.Captured(reflectance, relief, size, this));
}
