using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Sheet a drawing is laid on and the picture that shows it")]
public sealed record VectorView(PixelExtent Extent) {
    [Description("Side of one pixel on the sheet")] public UnitsNet.Length Pixel { get; init; } = VectorDrawing.UserUnit;
    [Description("Length on the sheet over the length drawn, 0.05 at 1:20")] public double Scale { get; init; } = 1d;
    [Description("Where the origin of the drawing lands on the sheet, from its top left corner")] public (UnitsNet.Length X, UnitsNet.Length Y) Origin { get; init; }
    [Description("Pixels of the sheet to pixels of the picture, perspective included")] public Matrix4x4 Projection { get; init; } = Matrix4x4.Identity;
    [Description("Pixels an outline may leave its curve by, the finest step at 0")] public float Flatness { get; init; }
    [Description("Amplitude of the noise that hides the steps of a gradient")] public float Dither { get; init; }

    public Matrix4x4 Placement(UnitsNet.Length unit)
        => new Matrix4x4(Matrix3x2.CreateScale((float)((unit / Pixel).ToDouble() * Scale))
            * Matrix3x2.CreateTranslation((float)(Origin.X / Pixel).ToDouble(), (float)(Origin.Y / Pixel).ToDouble())) * Projection;

    public double Pixels(UnitsNet.Length length, VectorMeasure measure) => (length / Pixel).ToDouble() * (measure is VectorMeasure.Drawing ? Scale : 1d);
}
