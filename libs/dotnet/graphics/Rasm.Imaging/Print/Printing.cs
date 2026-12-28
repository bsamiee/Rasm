using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Printing : ProceduralField {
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
