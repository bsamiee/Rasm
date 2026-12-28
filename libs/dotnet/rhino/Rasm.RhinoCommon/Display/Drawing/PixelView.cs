using System.ComponentModel;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CoreGraphics;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly ref struct PixelView {
    public Size Size { get; }
    public System.Drawing.Point Origin { get; }
    public Rectangle Region => new(Origin, Size);
    public int Stride { get; }
    public bool BottomUp { get; }
    public DisplayPixelFormat Format { get; }
    public ReadOnlySpan<byte> Bytes { get; }

    internal PixelView(Size size, int stride, DisplayPixelFormat format, ReadOnlySpan<byte> bytes, bool bottomUp = false, System.Drawing.Point origin = default) {
        Size = size;
        Origin = origin;
        Stride = stride;
        Format = format;
        Bytes = bytes;
        BottomUp = bottomUp;
    }

    public ReadOnlySpan<byte> Row(int index)
        => index >= 0 && index < Size.Height
            ? Bytes.Slice((BottomUp ? Size.Height - 1 - index : index) * Stride, Size.Width * Format.Bytes)
            : throw new ArgumentOutOfRangeException(nameof(index));

    [Description("Part of the picture, read in place. The part keeps the stride of the whole")]
    public PixelView Cropped(Rectangle area)
        => new(area.Size, Stride, Format, Bytes.Slice((BottomUp ? Size.Height - area.Bottom : area.Y) * Stride + area.X * Format.Bytes,
            (area.Height - 1) * Stride + area.Width * Format.Bytes), BottomUp, new System.Drawing.Point(Origin.X + area.X, Origin.Y + area.Y));

    [Description("Opacity of each pixel in rows from the top, for a picture of 8 bits per channel. In line work it says how much of the pixel a line covers")]
    public Memory2D<byte> Alpha() {
        byte[] alpha = GC.AllocateUninitializedArray<byte>(Size.Width * Size.Height);
        for (int y = 0; y < Size.Height; y++)
            Row(y).AsSpan2D(Size.Width, sizeof(uint)).GetColumn(sizeof(uint) - 1).CopyTo(alpha.AsSpan(y * Size.Width, Size.Width));
        return new Memory2D<byte>(alpha, Size.Height, Size.Width);
    }

    public DisplayImage.Pixels Copy()
        => new(Bytes.ToArray(), Size) { Format = Format, RowBytes = Stride, BottomUp = BottomUp };

    public Fin<Bitmap> ToBitmap() {
        fixed (byte* data = Bytes)
            return Filled((nint)data, Size, Stride, Format.Layout, BottomUp);

        static Fin<Bitmap> Filled(nint data, Size size, int stride, SKColorType layout, bool bottomUp)
            => Try.lift(() => new Bitmap(size.Width, size.Height, PixelFormat.Format32bppArgb)).Run()
                .Bind(picture => Convert(data, size, stride, layout, bottomUp, picture, System.Drawing.Point.Empty).Map(_ => picture).MapFail(error => {
                    picture.Dispose();
                    return error;
                }));
    }

    [Description("Writes the pixels at their place in a larger picture")]
    public Fin<Unit> Write(Bitmap picture, System.Drawing.Point at) {
        fixed (byte* data = Bytes)
            return Convert((nint)data, Size, Stride, Format.Layout, BottomUp, picture, at);
    }

    private static Fin<Unit> Convert(nint data, Size size, int stride, SKColorType layout, bool bottomUp, Bitmap picture, System.Drawing.Point at)
        => Fault.Unless(new Rectangle(System.Drawing.Point.Empty, picture.Size).Contains(new Rectangle(at, size)), RhinoReason.OutOfRange, (at, size, picture.Size))
            .Bind(_ => Try.lift(Fin<Unit> () => {
                BitmapData locked = picture.LockBits(new Rectangle(System.Drawing.Point.Empty, picture.Size), ImageLockMode.ReadWrite, PixelFormat.Format32bppArgb);
                try {
                    SKImageInfo info = new(size.Width, size.Height, layout, SKAlphaType.Unpremul);
                    using SKPixmap source = new(info, data, stride);
                    int step = bottomUp ? -locked.Stride : locked.Stride;
                    nint start = locked.Scan0 + (nint)(at.Y + (bottomUp ? size.Height - 1 : 0)) * locked.Stride + (nint)at.X * sizeof(uint);
                    SKImageInfo block = new(size.Width, step > 0 ? size.Height : 1, SKColorType.Bgra8888, SKAlphaType.Unpremul);
                    for (int y = 0; y < size.Height; y += block.Height) {
                        nint destination = start + (nint)y * step;
                        if (!source.ReadPixels(block, destination, int.Abs(step), 0, y))
                            return Fault.Of(RhinoReason.Declined, info, y);
                    }

                    return unit;
                } finally {
                    picture.UnlockBits(locked);
                }
            }).Run());

    internal static Fin<T> Read<T>(object source, Func<PixelView, T> read, NativeEntry<rhino_rows> draw, params ReadOnlySpan<object?> held)
        => Native.Rows<rhino_pixels, Fin<T>>(source, pixels => Read(pixels, read), draw, held)
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, source))).Bind(static result => result);

    internal static unsafe Fin<T> Read<T>(rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet((uint)pixels.format, out DisplayPixelFormat? format) && pixels.pixel_size == format.Bytes
            ? format.Stride(pixels.region.Size, pixels.stride, pixels.length).Bind(stride => pixels.data is null
                ? Fault.Of(RhinoReason.Missing, pixels.region)
                : Try.lift(() => read(new PixelView(pixels.region.Size, stride, format,
                    new ReadOnlySpan<byte>(pixels.data, (int)pixels.length), pixels.bottom_up, pixels.region.Location))).Run())
            : Fault.Of(RhinoReason.Mismatched, (pixels.format, pixels.pixel_size));
}

public closed record FrameMask {
    public sealed record Wires(Color Background, int Scale = 1) : FrameMask {
        public Option<Color> Mask { get; init; }
    }
    public sealed record Objects(Color Mask, Color Background) : FrameMask;
    public sealed record Specular(bool IgnoresTransparency = false) : FrameMask;

    internal rhino_frame_mask NativeRequest => this switch {
        Wires wires => new() {
            kind = wires.Mask.IsSome ? rhino_frame_mask_kind.wires_alpha : rhino_frame_mask_kind.wires,
            scale = wires.Scale, mask = Native.Argb(Conversions.Unset(wires.Mask)), background = Native.Argb(wires.Background),
        },
        Objects objects => new() {
            kind = rhino_frame_mask_kind.objects_alpha, scale = 1, mask = Native.Argb(objects.Mask), background = Native.Argb(objects.Background),
        },
        Specular specular => new() { kind = rhino_frame_mask_kind.specular, scale = 1, ignores_transparency = specular.IgnoresTransparency },
    };
}

public closed record FrameImage {
    public sealed record Depth(bool Inverted = false) : FrameImage;
    public sealed record Selection : FrameImage;
    public sealed record Masked(Size Size, Option<Guid> Mode, FrameMask Content) : FrameImage;

    public unsafe Fin<T> Read<T>(DisplayPipeline pipeline, Func<PixelView, T> read) {
        (Option<Guid> mode, rhino_frame_image request) = this switch {
            Depth depth => (None, new rhino_frame_image { kind = rhino_frame_image_kind.depth, inverts_depth = depth.Inverted }),
            Selection => (None, new rhino_frame_image { kind = rhino_frame_image_kind.selection }),
            Masked masked => (masked.Mode, new rhino_frame_image {
                kind = rhino_frame_image_kind.mask, mask = masked.Content.NativeRequest, width = masked.Size.Width, height = masked.Size.Height,
            }),
        };
        return Native.Sent(mode, id => PixelView.Read(this, read, rows => {
            rhino_frame_image image = request;
            image.mode = id;
            return HostNative.rhino_frame_image_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &image, *rows);
        }, pipeline));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BitmapImages {
    public static IO<SKImage> Of(Bitmap bitmap)
        => OperatingSystem.IsMacOS() ? OnMac(bitmap)
            : (from rows in use(IO.lift(() => bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb)), rows => IO.lift(() => bitmap.UnlockBits(rows)))
               let info = new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul)
               from image in IO.lift(() => Optional(SKImage.FromPixelCopy(info, rows.Scan0, rows.Stride)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)))
               select image).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<SKImage> OnMac(Bitmap bitmap)
        => IO.lift(() => Optional(Runtime.GetINativeObject<CGImage>(bitmap.GetHbitmap(), owns: false)).ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size)).Bind(static image => {
            using SKBitmap pixels = new(new SKImageInfo((int)image.Width, (int)image.Height, SKColorType.Bgra8888, SKAlphaType.Premul));
            using CGColorSpace? space = CGColorSpace.CreateSrgb();
            using (CGBitmapContext context = new(pixels.GetPixels(), pixels.Width, pixels.Height, 8, pixels.RowBytes, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little)) {
                context.SetBlendMode(CGBlendMode.Copy);
                context.DrawImage(new CGRect(0, 0, pixels.Width, pixels.Height), image);
            }

            pixels.SetImmutable();
            return Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(RhinoReason.Missing, pixels.Info));
        }));
}
