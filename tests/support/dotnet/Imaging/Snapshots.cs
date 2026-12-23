using System.Globalization;
using SkiaSharp;
using Xunit.Sdk;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Snapshots {
    public static SKSurface Raster(SKImageInfo info)
        => SKSurface.Create(info) ?? throw FailException.ForFailure(string.Create(CultureInfo.InvariantCulture,
            $"{nameof(SKSurface)}.{nameof(SKSurface.Create)} refused a {info.Width}×{info.Height} {info.ColorType}/{info.AlphaType} raster"));

    public static SKImage Draw(SKImageInfo info, Action<SKCanvas> draw, SKRectI? bounds = null) {
        using SKSurface surface = Raster(info);
        return surface.Captured(draw, bounds);
    }

    extension(SKSurface surface) {
        public SKImage Captured(Action<SKCanvas> draw, SKRectI? bounds = null) {
            SKCanvas canvas = surface.Canvas;
            using (new SKAutoCanvasRestore(canvas)) draw(canvas);
            return (bounds is { } area ? surface.Snapshot(area) : surface.Snapshot())
                ?? throw FailException.ForFailure($"{nameof(SKSurface)}.{nameof(SKSurface.Snapshot)} returned no image");
        }
    }
}
