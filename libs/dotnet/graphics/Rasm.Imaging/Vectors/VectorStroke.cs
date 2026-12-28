using System.ComponentModel;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorCap { Butt, Square, Round, Brushed }

public enum VectorJoin { Miter, Round, Bevel }

public sealed record VectorWidth(
    [property: Description("Share of the length of the subpath")] float Position,
    [property: Description("Half width on the left, 1 at the stroke's own width")] float Left,
    [property: Description("Half width on the right, 1 at the stroke's own width")] float Right);

public sealed record VectorStroke(VectorPaint Paint, float Width) {
    [Description("Lengths of the stroke are pixels of the view in place of units of the path")] public bool InPixels { get; init; }
    public VectorCap StartCap { get; init; }
    public VectorCap EndCap { get; init; }
    public VectorJoin Join { get; init; }
    [Description("Longest miter as a multiple of the width, a bevel beyond it")] public float MiterLimit { get; init; } = 4f;
    [Description("Lengths drawn and left out in turn")] public Seq<float> Dashes { get; init; }
    [Description("Length into the pattern at which the path starts")] public float DashPhase { get; init; }
    [Description("Distance of the stroke's middle from the path, positive on its left")] public float Offset { get; init; }
    [Description("Length over which the width grows from 0")] public float StartTaper { get; init; }
    [Description("Length over which the width falls to 0")] public float EndTaper { get; init; }
    public Seq<VectorWidth> Widths { get; init; }
    [Description("Width of one bristle of a brushed cap and its longest reach past the end")] public (float Width, float Reach) Bristles { get; init; }
}
