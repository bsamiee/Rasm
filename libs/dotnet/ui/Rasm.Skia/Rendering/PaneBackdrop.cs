using Rasm.Skia.Hosting;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PaneBackdrop {
    public static PaneBackdrop Empty { get; } = new();

    public Option<(SKImage Picture, SKRect Frame)> Behind { get; init; }
    public Func<BackdropShape, Option<(SKImage Picture, SKRect Frame)>> Drawn { get; init; } = static _ => None;
    public bool Native { get; init; }
}
