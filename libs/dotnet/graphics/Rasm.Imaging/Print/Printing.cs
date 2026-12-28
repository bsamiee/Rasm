using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Printing : ProceduralField {
    // --- [TABLES]

    public sealed record InkTable(PrintProcess Process) : Printing;

    public sealed record SeparationTable(PrintProcess Process, int Side) : Printing;

    public sealed record ScreenTile(Print_screen Screen, int Rounds, Option<Picture> Picture = default) : Printing;

    public sealed record ScreenTiles(Seq<Picture> Tiles) : Printing;

    public sealed record LampTable(PrintProcess Process, Viewing_lamp Lamp) : Printing;

    public sealed record Overprints(PrintProcess Process) : Printing;

    // --- [SHEETS]

    public sealed record SheetRelief(PrintedSheet Sheet) : Printing;

    public sealed record Copied(Picture Original, Photocopier Copier) : Printing;

    public sealed record Tones(PrintedSheet Sheet) : Printing;

    public sealed record Stage(PrintedSheet Sheet, PrintStage Wanted) : Printing;

    public sealed record Bits(PrintedSheet Sheet, Plate_setter Setter, Seq<Picture> Labels) : Printing;
}
