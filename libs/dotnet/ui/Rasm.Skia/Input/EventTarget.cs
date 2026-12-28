using System.Numerics;
using Rasm.Editing;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record EventTarget {
    public sealed record Focused : EventTarget;

    public sealed record At(SKPoint Point) : EventTarget;

    public sealed record Element(Key Id) : EventTarget;

    public sealed record Surface : EventTarget;

    public Option<SKPoint> Location => this is At at ? InputCoordinates.OptionalFinite(at.Point) : None;

    public EventTarget Transformed(SKMatrix matrix)
        => this is At at && !matrix.IsIdentity && InputCoordinates.IsFinite(matrix)
            ? new At(InputCoordinates.Projected(Vector4.Transform((Vector2)at.Point, (SKMatrix44)matrix))) : this;
}
