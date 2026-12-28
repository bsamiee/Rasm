using System.Numerics;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Printing : ProceduralField {
    public sealed record Stage(PrintedSheet Sheet, PrintStage Wanted) : Printing;

    public sealed record Bits(PrintedSheet Sheet, Plate_setter Setter, Seq<Picture> Labels) : Printing;

    public sealed record Overprints(PrintProcess Process) : Printing;

    public sealed record Captured(Picture Reflectance, Option<Picture> Relief, Vector2 Size, SheetCapture Capture) : Printing;

    public sealed record Form(Seq<BrushStroke> Strokes, Seq<(Structure_source Kind, Picture Picture)> Guides, float Smoothing) : Printing;
}
