using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorInterpolation { Oklab, Oklch, Encoded }

public sealed record VectorStop(Unicolour Color, float Position);

public sealed record VectorGradient(params Seq<VectorStop> Stops) {
    public VectorInterpolation Interpolation { get; init; }
    [Description("Color before the first stop and after the last")] public WrapMode Wrap { get; init; } = WrapMode.Clamp;
}

public sealed record VectorMeshPoint(Vector2 Position, Unicolour Color) {
    [Description("Control point of the edge to the point before it in the row")] public Vector2 Leading { get; init; } = Position;
    [Description("Control point of the edge to the point above")] public Vector2 Top { get; init; } = Position;
    [Description("Control point of the edge to the point after it in the row")] public Vector2 Trailing { get; init; } = Position;
    [Description("Control point of the edge to the point below")] public Vector2 Bottom { get; init; } = Position;
}

public closed record VectorPaint {
    public sealed record Solid(Unicolour Color) : VectorPaint;

    public closed record Pattern : VectorPaint {
        [Description("Units of the pattern to units of the shape")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
        [Description("Color multiplied into the pattern, its alpha the pattern's opacity")] public Unicolour Tint { get; init; } = s_white;
    }

    public sealed record Linear(VectorGradient Gradient, Vector2 Start, Vector2 End) : Pattern;

    public sealed record Radial(VectorGradient Gradient, Vector2 Center, float Radius) : Pattern {
        [Description("Circle of the first stop, a point at the center without one")] public Option<(Vector2 Center, float Radius)> Focus { get; init; }
    }

    public sealed record Conic(VectorGradient Gradient, Vector2 Center) : Pattern {
        public Angle Start { get; init; }
        [Description("Share of a turn from the first stop to the last")] public float Sweep { get; init; } = 1f;
    }

    public sealed record Mesh(Seq<VectorMeshPoint> Points, int Columns) : Pattern {
        [Description("Colors linear between points at 0, with continuous slopes at 1")] public float Smoothness { get; init; }
        public VectorInterpolation Interpolation { get; init; }
    }

    [Description("Picture with one pixel to a unit, in the encoding of the view that draws it")]
    public sealed record Image(PixelPass Picture) : Pattern {
        public WrapMode Across { get; init; } = WrapMode.Black;
        public WrapMode Down { get; init; } = WrapMode.Black;
    }

    private static readonly Unicolour s_white = new(ColourSpace.Rgb, 1d, 1d, 1d);

    public static implicit operator VectorPaint(Unicolour color) => new Solid(color);
}
