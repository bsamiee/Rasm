using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry.Paths;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorFillRule { NonZero, EvenOdd, Disjoint }

public sealed record VectorFill(VectorPaint Paint, VectorFillRule Rule = VectorFillRule.NonZero);

public sealed record VectorClip(VectorPath Path, VectorFillRule Rule = VectorFillRule.NonZero) {
    public float Opacity { get; init; } = 1f;
}

public closed record VectorNode {
    [Description("Units of the node to units of the group that holds it")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;

    public sealed record Shape(VectorPath Path) : VectorNode {
        public Option<VectorFill> Fill { get; init; }
        [Description("Stroke painted over the fill, both blending with what lies below as one object")] public Option<VectorStroke> Stroke { get; init; }
        public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    }

    public sealed record Group(params Seq<VectorNode> Nodes) : VectorNode {
        public Option<VectorClip> Clip { get; init; }
    }
}

[Description("Nodes from the lowest to the topmost")]
public sealed record VectorDrawing(params Seq<VectorNode> Nodes);
