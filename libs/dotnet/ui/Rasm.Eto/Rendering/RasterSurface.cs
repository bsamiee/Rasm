using Eto.Drawing;
using Rasm.Skia;
using SkiaSharp;

namespace Rasm.Eto.Rendering;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RasterSurface(SKImageInfo format) : IDisposable {
    private Option<Bitmap> _held;

    internal Fin<Unit> Drawn(Graphics graphics, Action<SKCanvas> paint, RectangleF clip, Size logical, float scale) {
        if (logical.Width <= 0 || logical.Height <= 0) return unit;
        Size pixels = Size.Ceiling(logical * scale);
        SKRectI whole = SKRectI.Create(pixels.Width, pixels.Height);
        (Bitmap target, SKRectI stale) = _held.Filter(bitmap => bitmap.Size == pixels)
            .Map(bitmap => (bitmap, SKRectI.Intersect(whole,
                SKRectI.Ceiling(SKRect.Create(clip.X * scale, clip.Y * scale, clip.Width * scale, clip.Height * scale), outwards: true))))
            .IfNone(() => {
                Bitmap made = new(pixels, PixelFormat.Format32bppRgba);
                _held.Iter(static bitmap => bitmap.Dispose());
                _held = made;
                return (made, whole);
            });
        return stale.IsEmpty ? unit : Paint(target, format, stale, scale, paint).Map(_ => {
            graphics.ImageInterpolation = ImageInterpolation.None;
            graphics.DrawImage(target, new RectangleF(PointF.Empty, logical));
            return unit;
        });
    }

    public void Dispose() {
        _held.Iter(static bitmap => bitmap.Dispose());
        _held = None;
    }

    internal static Fin<Unit> Paint(Bitmap target, SKImageInfo format, SKRectI stale, float scale, Action<SKCanvas> paint) {
        using BitmapData data = target.Lock();
        using SKSurface? surface = SKSurface.Create(format.WithSize(target.Width, target.Height), data.Data, data.ScanWidth);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, target.Size)).Bind(held => {
            held.Canvas.SetMatrix(data.Flipped ? SKMatrix.CreateScaleTranslation(1f, -1f, 0f, target.Height) : SKMatrix.Identity);
            held.Canvas.ClipRect(stale);
            held.Canvas.Scale(scale);
            return IO.lift(() => paint(held.Canvas)).RunSafe();
        });
    }
}
