using System.Numerics;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Processing;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class FrameQuad {
    public Vector2 TopLeft { get; }
    public Vector2 TopRight { get; }
    public Vector2 BottomRight { get; }
    public Vector2 BottomLeft { get; }

    public Matrix4x4 Homography { get; }
    internal Matrix4x4 Inverse { get; }

    internal bool Mirrored => Turn(BottomLeft, TopLeft, TopRight) < 0f;

    [MethodShape]
    public static Fin<FrameQuad> Validated(Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) {
        (Vector2 topLeft, Vector2 topRight, Vector2 bottomRight, Vector2 bottomLeft) corners = (topLeft, topRight, bottomRight, bottomLeft);
        Vector4 turns = new(Turn(bottomLeft, topLeft, topRight), Turn(topLeft, topRight, bottomRight),
            Turn(topRight, bottomRight, bottomLeft), Turn(bottomRight, bottomLeft, topLeft));
        return from valid in Fault.Unless(
                Vector4.AllWhereAllBitsSet(Vector4.IsFinite(turns)) && (Vector4.GreaterThanAll(turns, Vector4.Zero) || Vector4.LessThanAll(turns, Vector4.Zero)),
                ImagingReason.Degenerate, corners)
               from relative in Try.lift(() => new ProjectiveTransformBuilder()
                       .AppendQuadDistortion(Vector2.Zero, topRight - topLeft, bottomRight - topLeft, bottomLeft - topLeft)
                       .BuildMatrix(new Size(1, 1)))
                   .Run()
                   .MapFail(error => Fault.Of(ImagingReason.Degenerate, corners, inner: error))
               from inverse in float.IsNormal(relative.GetDeterminant()) && Matrix4x4.Invert(relative, out Matrix4x4 inverted) ? Fin.Succ(inverted) : Fault.Of(ImagingReason.Degenerate, corners)
               select new FrameQuad(
                   topLeft, topRight, bottomRight, bottomLeft,
                   relative * Matrix4x4.CreateTranslation(new Vector3(topLeft, 0f)), Matrix4x4.CreateTranslation(new Vector3(-topLeft, 0f)) * inverse);
    }

    private static float Turn(Vector2 previous, Vector2 corner, Vector2 next) => Vector2.Cross(corner - previous, next - corner);
}
