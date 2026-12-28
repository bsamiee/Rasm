using System.Globalization;
using SkiaSharp;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Snapshots {
    public static SKSurface Raster(SKImageInfo info)
        => SKSurface.Create(info) ?? throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture,
            $"{nameof(SKSurface)}.{nameof(SKSurface.Create)} refused a {info.Width}×{info.Height} {info.ColorType}/{info.AlphaType} raster"));

    public static SKImage Draw(SKImageInfo info, Action<SKCanvas> draw) {
        using SKSurface surface = Raster(info);
        return surface.Captured(draw);
    }

    extension(SKSurface surface) {
        public SKImage Captured(Action<SKCanvas> draw) {
            SKCanvas canvas = surface.Canvas;
            using (new SKAutoCanvasRestore(canvas)) draw(canvas);
            return surface.Snapshot() ?? throw FailException.ForFailure($"{nameof(SKSurface)}.{nameof(SKSurface.Snapshot)} returned no image");
        }
    }
}
