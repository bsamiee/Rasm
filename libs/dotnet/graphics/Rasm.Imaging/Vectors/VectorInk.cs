using System.ComponentModel;
using Rasm.Editing.Values;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorFillRule { NonZero, EvenOdd, NonOverlapping }

public enum VectorCap { Butt, Square, Round, Brushed }

public enum VectorJoin { Miter, Round, Bevel }

[Description("Drawing lengths shrink with the drawing. Sheet lengths stay the same at every scale")]
public enum VectorMeasure { Drawing, Sheet }

public closed record VectorInk(VectorPaint Paint) {
    public sealed record Fill(VectorPaint Paint) : VectorInk(Paint) {
        public VectorFillRule Rule { get; init; }
    }

    public sealed record Stroke(VectorPaint Paint, UnitsNet.Length Width) : VectorInk(Paint) {
        [Description("What every length of the stroke is measured on")] public VectorMeasure Measure { get; init; }
        public VectorCap StartCap { get; init; }
        public VectorCap EndCap { get; init; }
        public VectorJoin Join { get; init; }
        [Description("Longest miter as a multiple of the width, a bevel beyond it")] public float MiterLimit { get; init; } = 4f;
        [Description("Lengths drawn where positive, a dot at 0, and left out where negative, solid without any left out")]
        public Seq<UnitsNet.Length> Dashes { get; init; }
        [Description("Length into the pattern at which the path starts")] public UnitsNet.Length DashPhase { get; init; }
        [Description("Distance of the stroke's middle from the path, positive on its left")] public UnitsNet.Length Offset { get; init; }
        [Description("Length over which the width grows from 0")] public UnitsNet.Length StartTaper { get; init; }
        [Description("Length over which the width falls to 0")] public UnitsNet.Length EndTaper { get; init; }
        [Description("Shares of the half width on the left and the right, at shares of the length of the subpath")]
        public Seq<(Fraction At, Fraction Left, Fraction Right)> Profile { get; init; }
        [Description("Width of one bristle of a brushed cap and its longest reach past the end")]
        public (UnitsNet.Length Width, UnitsNet.Length Reach) Bristles { get; init; }
    }
}
