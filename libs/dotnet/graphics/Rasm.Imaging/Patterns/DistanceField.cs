using System.ComponentModel;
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

[SmartEnum<string>]
public sealed partial class ShapeOperation {
    public static readonly ShapeOperation Union = new("union");
    public static readonly ShapeOperation Difference = new("difference");
    public static readonly ShapeOperation Intersection = new("intersection");
    public static readonly ShapeOperation Morph = new("morph");
}

public closed record DistanceField {

    // --- [PRIMITIVES]

    public sealed record Empty : DistanceField;

    public sealed record Shape(ShapePrimitive Settings, Vector2 Half) : DistanceField {
        [Description("Rectangle of any size, endless along an axis whose half is infinite")]
        public static Shape Box(Vector2 half, float roundness = 0f) => new(ShapePrimitive.Default with { Kind = ShapeKind.Box, Roundness = roundness }, half);
    }

    public sealed record Capsule(Vector2 Start, Vector2 End, float From, float To) : DistanceField;

    // --- [OPERATORS]

    public sealed record Placed(DistanceField Field, Vector2 Center, Angle Rotation) : DistanceField;

    public sealed record Inverted(DistanceField Field) : DistanceField;

    [Description("The outline of a field, as a line of this width along its edge")]
    public sealed record Outlined(DistanceField Field, float Width) : DistanceField;

    [Description("Copies of a field at every place two steps lead to. Each point reads the copy whose middle lies nearest, and a step of zero leaves one row of them")]
    public sealed record Repeated(DistanceField Field, Vector2 Along, Vector2 Up, Vector2 Middle = default) : DistanceField;

    [Description("Two fields by one operation, whose amount is the width they blend over, or the progress of a morph")]
    public sealed record Joined(DistanceField First, DistanceField Second, ShapeOperation Operation, float Amount) : DistanceField;

    // --- [FRAMES]

    public static float Band(ShortSideLength feather, PixelExtent extent) => float.Max((float)feather.Pixels(extent), 1f);

    public static Matrix3x2 Frame(PixelExtent extent, Vector2 center, Angle rotation)
        => Matrix3x2.CreateTranslation(-center) * Matrix3x2.CreateScale(new Vector2(1f, -1f) / extent.ShortSide) * Matrix3x2.CreateRotation(-(float)rotation.Radians);

    public static Vector2 Point(PixelExtent extent, UnitPoint at) => extent.Point(at.Vector - UnitPoint.Center.Vector) * new Vector2(1f, -1f) / extent.ShortSide;

    public static DistanceField HalfPlane(PixelExtent extent, Vector2 edge, Angle facing) {
        float reach = 2f * (extent.Width + extent.Height) / extent.ShortSide;
        (float sine, float cosine) = float.SinCos((float)facing.Radians);
        return new Placed(Shape.Box(new Vector2(reach)), edge - reach * new Vector2(cosine, sine), facing);
    }
}
