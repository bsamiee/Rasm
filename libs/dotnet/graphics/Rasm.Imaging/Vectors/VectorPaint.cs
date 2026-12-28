using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VectorMeshPoint(Complex Position, Unicolour Color) {
    [Description("Control point of the edge to the point before it in the row")] public Complex Leading { get; init; } = Position;
    [Description("Control point of the edge to the point above")] public Complex Top { get; init; } = Position;
    [Description("Control point of the edge to the point after it in the row")] public Complex Trailing { get; init; } = Position;
    [Description("Control point of the edge to the point below")] public Complex Bottom { get; init; } = Position;
}

public closed record VectorPaint {
    public sealed record Solid(Unicolour Color) : VectorPaint;

    public closed record Pattern : VectorPaint {
        [Description("Units of the pattern to units of the shape")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
        [Description("Color multiplied into the pattern, its alpha the pattern's opacity")] public Unicolour Tint { get; init; } = Css.White;
    }

    public closed record Gradient(ColorRamp Ramp) : Pattern {
        [Description("Color before the start of the ramp and after its end")] public WrapMode Wrap { get; init; } = WrapMode.Clamp;
    }

    public sealed record Linear(ColorRamp Ramp, Complex Start, Complex End) : Gradient(Ramp);

    public sealed record Radial(ColorRamp Ramp, Complex Center, double Radius) : Gradient(Ramp) {
        [Description("Center of the circle the ramp starts on, that of the outer circle where none is stated")] public Option<Complex> FocalPoint { get; init; }
        public double FocalRadius { get; init; }
    }

    public sealed record Conic(ColorRamp Ramp, Complex Center) : Gradient(Ramp) {
        public Angle Start { get; init; }
        [Description("Turn from the start of the ramp to its end")] public Angle Sweep { get; init; } = Angle.FromRevolutions(1);
    }

    public sealed record Mesh(Seq<VectorMeshPoint> Points, int Columns) : Pattern {
        [Description("Colors linear between points at 0, with continuous slopes at 1")] public Fraction Smoothness { get; init; }
        [Description("Space colors mix in, as in a ramp. A mesh has no single path of hue, so Oklch mixes as Oklab")] public ColourSpace Space { get; init; } = ColourSpace.Oklab;
    }

    [Description("Drawing repeated without end over the lattice of two steps")]
    public sealed record Repeated(VectorDrawing Cell, Complex Across, Complex Down) : Pattern;

    [Description("Picture with one pixel to a unit")]
    public sealed record Image(Picture Picture) : Pattern {
        public WrapMode Across { get; init; } = WrapMode.Black;
        public WrapMode Down { get; init; } = WrapMode.Black;
    }

    public static implicit operator VectorPaint(Unicolour color) => new Solid(color);
}
