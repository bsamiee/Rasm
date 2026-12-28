using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ChartTool(Interaction, Brush, Measurement, ImageMark, Scrub);

public sealed record Measurement(Bound<Seq<Vector2>> Points) {
    public bool Closed { get; init; }
}

public sealed record Scrub(Bound<Vector2> At) {
    private static readonly Grips<Vector2> s_grip = Grips.Fixed([Lens.identity<Vector2>()]);

    internal Interaction.Drag Drag => new Interaction.Drag<Vector2>(At, s_grip) { Ground = CursorShape.Crosshair };
}
