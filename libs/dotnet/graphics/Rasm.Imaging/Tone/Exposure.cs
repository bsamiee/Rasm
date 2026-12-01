using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Tone;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Metering(float Low, float High, float Center, Vector2 Start, Vector2 End) {
    public const float MiddleGray = 0.18f;

    public static Metering Default { get; } = new(0f, 1f, 0f, Vector2.Zero, Vector2.One);

    public Rectangle Window(PixelExtent extent) =>
        (Vector2.Round(extent.Point(Start)), Vector2.Round(extent.Point(End))) switch {
            var (start, end) => Rectangle.Intersect(Rectangle.FromLTRB((int)start.X, (int)start.Y, (int)end.X, (int)end.Y), new Rectangle(0, 0, extent.Width, extent.Height)),
        };
}
