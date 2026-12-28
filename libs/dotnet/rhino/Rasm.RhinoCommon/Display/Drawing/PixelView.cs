using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly ref struct PixelView {
    public PixelExtent Extent { get; }
    public Size Size => new(Extent.Width, Extent.Height);
    public System.Drawing.Point Origin { get; }
    public Rectangle Region => new(Origin, Size);
    public int Stride { get; }
    public bool BottomUp { get; }
    public DisplayPixelFormat Format { get; }
    public ReadOnlySpan<byte> Bytes { get; }

    internal PixelView(PixelExtent extent, int stride, DisplayPixelFormat format, ReadOnlySpan<byte> bytes, bool bottomUp = false, System.Drawing.Point origin = default) {
        Extent = extent;
        Origin = origin;
        Stride = stride;
        Format = format;
        Bytes = bytes;
        BottomUp = bottomUp;
    }

    public ReadOnlySpan<byte> Row(int index)
        => index >= 0 && index < Extent.Height
            ? Bytes.Slice((BottomUp ? Extent.Height - 1 - index : index) * Stride, Extent.Width * Format.Bytes)
            : throw new ArgumentOutOfRangeException(nameof(index));

    [SupportedOSPlatform("macos")]
    public Fin<TextureLease> Upload(TexturePool textures)
        => textures.Leased(new TextureShape(Extent, Format.Map(
            rgba32f: MTLPixelFormat.RGBA32Float, rgba16f: MTLPixelFormat.RGBA16Float,
            rgba8: MTLPixelFormat.RGBA8Unorm, bgra8: MTLPixelFormat.BGRA8Unorm), MTLTextureUsage.ShaderRead), Bytes, BottomUp ? -Stride : Stride);

    public DisplayImage.Pixels Copy()
        => new(Bytes.ToArray(), Size) { Format = Format, RowBytes = Stride, BottomUp = BottomUp };

    public Fin<Bitmap> ToBitmap() {
        fixed (byte* data = Bytes)
            return Convert((nint)data, Size, Stride, Format.Layout, BottomUp);

        static Fin<Bitmap> Convert(nint data, Size size, int stride, SKColorType layout, bool bottomUp)
            => Try.lift(() => new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb)).Run()
                .Bind(bitmap => Try.lift(Fin<Bitmap> () => {
                    BitmapData locked = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
                    try {
                        SKImageInfo info = new(size.Width, size.Height, layout, SKAlphaType.Unpremul);
                        using SKPixmap source = new(info, data, stride);
                        int step = bottomUp ? -locked.Stride : locked.Stride;
                        nint start = locked.Scan0 + (bottomUp ? (nint)(size.Height - 1) * locked.Stride : 0);
                        SKImageInfo block = new(size.Width, step > 0 ? size.Height : 1, SKColorType.Bgra8888, SKAlphaType.Unpremul);
                        for (int y = 0; y < size.Height; y += block.Height) {
                            nint destination = start + (nint)y * step;
                            if (!source.ReadPixels(block, destination, int.Abs(step), 0, y))
                                return Fault.Of(RhinoReason.Declined, info, y);
                        }

                        return bitmap;
                    } finally {
                        bitmap.UnlockBits(locked);
                    }
                }).Run().MapFail(error => {
                    bitmap.Dispose();
                    return error;
                }));
    }

    internal static unsafe Fin<T> Read<T>(rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet((uint)pixels.format, out DisplayPixelFormat? format) && pixels.pixel_size == format.Bytes
            ? format.Storage(pixels.region.Size, pixels.stride, pixels.length).Bind(storage => pixels.data is null
                ? Fault.Of(RhinoReason.Missing, pixels.region)
                : Try.lift(() => read(new PixelView(storage.Extent, storage.Stride, format,
                    new ReadOnlySpan<byte>(pixels.data, (int)pixels.length), pixels.bottom_up, pixels.region.Location))).Run())
            : Fault.Of(RhinoReason.Mismatched, (pixels.format, pixels.pixel_size));
}
