using System.Numerics;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class InputCoordinates {
    internal static float Finite(float value) => float.IsFinite(value) ? value : 0f;

    internal static Vector2 Finite(Vector2 vector) => new(Finite(vector.X), Finite(vector.Y));

    internal static bool IsFinite(SKPoint point) => float.IsFinite(point.X) && float.IsFinite(point.Y);

    internal static bool IsFinite(SKMatrix matrix)
        => float.IsFinite(matrix.ScaleX) && float.IsFinite(matrix.SkewX) && float.IsFinite(matrix.TransX)
            && float.IsFinite(matrix.SkewY) && float.IsFinite(matrix.ScaleY) && float.IsFinite(matrix.TransY)
            && float.IsFinite(matrix.Persp0) && float.IsFinite(matrix.Persp1) && float.IsFinite(matrix.Persp2);

    internal static Option<SKPoint> OptionalFinite(Option<SKPoint> point) => point.Filter(IsFinite);

    internal static float Added(float held, float delta) => (float)double.Clamp((double)held + delta, float.MinValue, float.MaxValue);

    internal static Vector2 Added(Vector2 held, Vector2 delta) => new(Added(held.X, delta.X), Added(held.Y, delta.Y));

    internal static SKPoint Projected(Vector4 point) => point.W is not 0f and > float.NegativeInfinity and < float.PositiveInfinity
        ? new(point.X / point.W, point.Y / point.W) : new(float.NaN, float.NaN);

    internal static Vector2 ProjectedVector(Matrix4x4 matrix, Vector4 origin, Vector2 vector, bool keepLength) {
        Vector4 tangent = Vector4.Transform(new Vector4(vector, 0f, 0f), matrix);
        double x = (tangent.X - (double)origin.X / origin.W * tangent.W) / origin.W;
        double y = (tangent.Y - (double)origin.Y / origin.W * tangent.W) / origin.W;
        double scale = keepLength && double.Hypot(x, y) is > 0d and < double.PositiveInfinity and var length
            ? double.Hypot(vector.X, vector.Y) / length : 1d;
        return new((float)(x * scale), (float)(y * scale));
    }
}
