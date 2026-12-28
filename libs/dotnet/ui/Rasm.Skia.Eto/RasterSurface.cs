using Eto.Drawing;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class RasterSurface : IDisposable {
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private Option<(Bitmap Image, bool Flipped)> _held;

    internal static SKImageInfo Format(BitmapData data, Size size = default)
        => new(size.Width, size.Height, (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
            data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul, s_srgb);

    public Fin<Unit> Drawn(Graphics graphics, SKImage image, RectangleF destination)
        => Updated(new Size(image.Width, image.Height), (bitmap, _) => {
            using BitmapData data = bitmap.Lock();
            return Fault.Unless(image.ReadPixels(Format(data, bitmap.Size), data.Data, data.ScanWidth), SkiaReason.Unreadable, bitmap.Size).Map(_ => data.Flipped);
        }).Bind(_ => Drawn(graphics, destination));

    public Fin<Unit> Drawn(Graphics graphics, RectangleF destination)
        => Drawn(graphics, destination, None);

    private Fin<Unit> Drawn(Graphics graphics, RectangleF destination, Option<RectangleF> source)
        => _held.ToFin(Fault.Of(SkiaReason.Missing, destination)).Bind(frame => Try.lift(() => {
            using IDisposable transform = graphics.SaveTransformState();
            _ = Optional(frame.Flipped ? destination.Top + destination.Bottom : (float?)null).Iter(offset => {
                graphics.TranslateTransform(0f, offset);
                graphics.ScaleTransform(1f, -1f);
            });
            source.Match(
                Some: pixels => graphics.DrawImage(frame.Image, pixels, destination),
                None: () => graphics.DrawImage(frame.Image, destination));
            return unit;
        }).Run());

    public Fin<Unit> Drawn(Graphics graphics, RectangleF destination, float scale, Action<SKCanvas> paint) => Drawn(graphics, destination, scale, paint, None);

    internal Fin<Unit> Drawn(Graphics graphics, RectangleF destination, float scale, Action<SKCanvas> paint, Option<RectangleF> clip)
        => destination.Width <= 0f || destination.Height <= 0f ? unit : Updated(Size.Ceiling(destination.Size * scale), (target, fresh) => {
            SKRectI whole = SKRectI.Create(target.Width, target.Height);
            SKRectI stale = clip.Filter(_ => !fresh).Map(area => SKRectI.Intersect(whole,
                SKRectI.Ceiling(SKRect.Create(area.X * scale, area.Y * scale, area.Width * scale, area.Height * scale), outwards: true))).IfNone(whole);
            return stale.IsEmpty ? false : Paint(target, stale, scale, canvas => {
                canvas.Clear(SKColors.Transparent);
                paint(canvas);
            }).Map(static _ => false);
        }).Bind(_ => {
            ImageInterpolation prior = graphics.ImageInterpolation;
            try {
                graphics.ImageInterpolation = ImageInterpolation.None;
                return Drawn(graphics, destination, new RectangleF(PointF.Empty, destination.Size * scale));
            } finally {
                graphics.ImageInterpolation = prior;
            }
        });

    private Fin<Unit> Updated(Size size, Func<Bitmap, bool, Fin<bool>> paint)
        => Try.lift(Fin<Unit> () => {
            Option<Bitmap> cached = _held.Filter(frame => frame.Image.Size == size).Map(static frame => frame.Image);
            Bitmap target = cached.IfNone(() => {
                Dispose();
                return new Bitmap(size, PixelFormat.Format32bppRgba);
            });
            _held = Some((target, false));
            return paint(target, cached.IsNone).Map(flipped => {
                _held = Some((target, flipped));
                return unit;
            });
        }).Run().MapFail(error => fun(Dispose)().Return(error));

    internal static Fin<Unit> Paint(Bitmap target, SKRectI stale, float scale, Action<SKCanvas> paint) {
        using BitmapData data = target.Lock();
        using SKSurface? surface = SKSurface.Create(Format(data, target.Size), data.Data, data.ScanWidth);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, target.Size)).Bind(held => {
            held.Canvas.SetMatrix(data.Flipped ? SKMatrix.CreateScaleTranslation(1f, -1f, 0f, target.Height) : SKMatrix.Identity);
            held.Canvas.ClipRect(stale);
            held.Canvas.Scale(scale);
            return IO.lift(() => paint(held.Canvas)).RunSafe();
        });
    }

    public void Dispose() {
        Option<(Bitmap Image, bool Flipped)> held = _held;
        _held = None;
        held.Iter(static frame => frame.Image.Dispose());
    }
}
