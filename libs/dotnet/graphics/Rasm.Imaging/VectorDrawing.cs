using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging;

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

[Description("Drawing another one shows through")]
public sealed record VectorMask(VectorDrawing Drawing) {
    [Description("What of the drawing lets the other show")] public MaskKey Key { get; init; } = MaskKey.Alpha;
    public bool Inverted { get; init; }

    public static VectorMask Clip(VectorPath outline, VectorFillRule rule = VectorFillRule.NonZero)
        => new(new VectorDrawing.Shape(outline, new VectorInk.Fill(Css.Black) { Rule = rule }));
}

public closed record VectorDrawing {
    [Description("Inks from the lowest to the topmost, which meet what lies below as one object")]
    public sealed record Shape(VectorPath Path, params Seq<VectorInk> Inks) : VectorDrawing;

    [Description("Drawings from the lowest to the topmost")]
    public sealed record Group(params Seq<VectorDrawing> Drawings) : VectorDrawing {
        [Description("Blends its drawings with each other alone before the group meets what lies below")] public bool Isolated { get; init; }
    }

    public static UnitsNet.Length UserUnit { get; } = UnitsNet.Length.FromInches(QuantityValue.FromTerms(1, 96));

    [Description("Length one unit measures, that of the drawing around it where none is stated, 1/96 inch where none is around it")]
    public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Placement in the drawing around it, in the units of that drawing")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    [Description("In the units of the drawing it masks")] public Option<VectorMask> Mask { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;

    public (Matrix3x2 Placement, UnitsNet.Length Unit) Placed(UnitsNet.Length around) {
        UnitsNet.Length unit = Unit.IfNone(around);
        return (Matrix3x2.CreateScale((float)(unit / around).ToDouble()) * Transform, unit);
    }

    // --- [PICTURES]

    [Description("Its colors in this encoding, sRGB where none is stated")]
    public Picture Ink(VectorView view, Option<ColorEncoding> encoding = default) {
        DrawnVectors drawn = new(this, view, VectorReading.Ink, encoding.IfNone(ColorEncoding.Srgb));
        return new Picture.Generated(view.Extent, drawn).Converted(drawn.Page, drawn.Working);
    }

    [Description("What the drawing holds at each pixel, its colors in sRGB")]
    public Picture Read(VectorView view, VectorReading reading) => new Picture.Generated(view.Extent, new DrawnVectors(this, view, reading, ColorEncoding.Srgb));
}

public enum VectorReading {
    [Description("Premultiplied color")] Ink,
    [Description("Share of each pixel the drawing covers, whatever its opacity")] Coverage,
    [Description("Pixels to the nearest edge, negative inside, then the direction out of the shape, then coverage")] Distance,
    [Description("Distance in three channels, for a map read larger than it was drawn")] MultichannelDistance,
    [Description("Distance along the path, half width, pressure and side of the nearest stroke")] Stroke,
}

public sealed record DrawnVectors(VectorDrawing Drawing, VectorView View, VectorReading Reading, ColorEncoding Working) : ProceduralField {
    [Description("Colors nearest to the working ones in which a drawing blends: sRGB, Display P3 or Rec. 2020, linear or on the sRGB curve")]
    public ColorEncoding Page
        => new(Working.Gamut == Gamut.StandardRgb || Working.Gamut == Gamut.DisplayP3 ? Working.Gamut : Gamut.Rec2020, Working.Transfer is Transfer.Linear ? Working.Transfer : Transfer.Gamma.Srgb);
}

[Description("Sheet a drawing is laid on and the picture that shows it")]
public sealed record VectorView(PixelExtent Extent) {
    [Description("Side of one pixel on the sheet")] public UnitsNet.Length Pixel { get; init; } = VectorDrawing.UserUnit;
    [Description("Length on the sheet over the length drawn, 0.05 at 1:20")] public double Scale { get; init; } = 1d;
    [Description("Where the origin of the drawing lands on the sheet, from its top left corner")] public (UnitsNet.Length X, UnitsNet.Length Y) Origin { get; init; }
    [Description("Pixels of the sheet to pixels of the picture, perspective included")] public Matrix4x4 Projection { get; init; } = Matrix4x4.Identity;
    [Description("Pixels an outline may leave its curve by, the finest step at 0")] public float Flatness { get; init; }
    [Description("Amplitude of the noise that hides the steps of a gradient")] public float Dither { get; init; }
    [Description("Pixels from an edge at which a distance ends")] public float Reach { get; init; }

    public Matrix4x4 Placement(UnitsNet.Length unit)
        => new Matrix4x4(Matrix3x2.CreateScale((float)((unit / Pixel).ToDouble() * Scale))
            * Matrix3x2.CreateTranslation((float)(Origin.X / Pixel).ToDouble(), (float)(Origin.Y / Pixel).ToDouble())) * Projection;

    public double Pixels(UnitsNet.Length length, VectorMeasure measure) => (length / Pixel).ToDouble() * (measure is VectorMeasure.Drawing ? Scale : 1d);
}
