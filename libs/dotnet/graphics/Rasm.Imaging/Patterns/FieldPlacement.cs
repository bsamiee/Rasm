using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);

    public Matrix3x2 Shares(PixelExtent extent)
        => Matrix3x2.CreateRotation((float)Rotation.Radians) * Matrix3x2.CreateScale(new Vector2(extent.ShortSide, -extent.ShortSide))
            * Matrix3x2.CreateTranslation(extent.Point(Center.Vector))
            * Matrix3x2.CreateScale(new Vector2(1f / extent.Width, 1f / extent.Height));
}
