using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Printing : ProceduralField {
    public sealed record InkFilms(Print_process Process) : Printing;

    public sealed record ScreenTile(Print_screen Screen, int Rounds, Option<PixelPass> Picture = default) : Printing;

    public sealed record ScreenTiles(Seq<PixelPass> Tiles) : Printing;

    public sealed record SeparationTable(Print_process Process) : Printing;

    public sealed record LampTable(Print_illuminant Illumination) : Printing;

    public sealed record Stage(PrintedSheet Sheet, PrintStage Wanted) : Printing;

    public sealed record Dots(PixelPass Plates) : Printing;

    public sealed record Engraving(PixelPass Picture, PixelPass Palette, Option<(EngravingRelief Kind, PixelPass Picture)> Relief,
        Engraved_lines First, Engraved_lines Crossing, float Spacing, float Bend) : Printing;
}
