using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.InteropServices;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.ImageIO;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SampleLayout(int Bits, bool Floating, bool Little, int Word, int Stride, int Pixel, int Color, int Offset, int Alpha, bool Associated, Option<(byte[] Entries, int Components)> Table) {
    internal static Fin<SampleLayout> Of(CGImage image) =>
        from space in Optional(image.ColorSpace).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGImage.ColorSpace)))
        let model = space.Model
        let color = model is CGColorSpaceModel.Indexed ? 1 : (int)space.Components
        from modeled in Fault.Unless(model is CGColorSpaceModel.Monochrome or CGColorSpaceModel.RGB or CGColorSpaceModel.Indexed, ImagingReason.Unsupported, model)
        from packed in Fault.Unless(image.PixelFormatInfo is CGImagePixelFormatInfo.Packed, ImagingReason.Unsupported, image.PixelFormatInfo)
        let first = image.AlphaInfo is CGImageAlphaInfo.PremultipliedFirst or CGImageAlphaInfo.First or CGImageAlphaInfo.NoneSkipFirst
        let extra = image.AlphaInfo is not (CGImageAlphaInfo.None or CGImageAlphaInfo.Only)
        let bits = (int)image.BitsPerComponent
        let floating = image.BitmapInfo.HasFlag(CGBitmapFlags.FloatComponents)
        from sized in Fault.Unless(
            image.AlphaInfo is not CGImageAlphaInfo.Only && (floating ? bits is 16 or 32 : bits is 8 or 16 or 32) && image.BitsPerPixel == bits * (color + (extra ? 1 : 0)),
            ImagingReason.Unsupported, (bits, image.BitsPerPixel, image.AlphaInfo))
        let order = image.ByteOrderInfo
        select new SampleLayout(
            bits, floating, order is CGImageByteOrderInfo.ByteOrder16Little or CGImageByteOrderInfo.ByteOrder32Little,
            order switch { CGImageByteOrderInfo.ByteOrder16Little or CGImageByteOrderInfo.ByteOrder16Big => 2, CGImageByteOrderInfo.ByteOrder32Little or CGImageByteOrderInfo.ByteOrder32Big => 4, _ => bits / 8 },
            (int)image.BytesPerRow, (int)image.BitsPerPixel / 8, color, first ? 1 : 0,
            image.AlphaInfo switch { CGImageAlphaInfo.PremultipliedFirst or CGImageAlphaInfo.First => 0, CGImageAlphaInfo.PremultipliedLast or CGImageAlphaInfo.Last => color, _ => -1 },
            image.AlphaInfo is CGImageAlphaInfo.PremultipliedFirst or CGImageAlphaInfo.PremultipliedLast,
            model is CGColorSpaceModel.Indexed ? Optional(space.GetBaseColorSpace()).Map(baseSpace => (space.GetColorTable(), (int)baseSpace.Components)) : None);

    internal void Filled(ReadOnlySpan<byte> data, int width, int height, CIImageOrientation orientation, Span<Vector4> texels) {
        Span<byte> row = new byte[width * Pixel];
        bool turned = orientation is CIImageOrientation.LeftTop or CIImageOrientation.RightTop or CIImageOrientation.RightBottom or CIImageOrientation.LeftBottom;
        int across = turned ? height : width;
        for (int y = 0; y < height; y++) {
            data.Slice(y * Stride, row.Length).CopyTo(row);
            if (Little && Word > 1)
                for (int at = 0; at + Word <= row.Length; at += Word)
                    row.Slice(at, Word).Reverse();
            for (int x = 0; x < width; x++) {
                ReadOnlySpan<byte> pixel = row.Slice(x * Pixel, Pixel);
                Vector3 stored = Colored(pixel);
                float alpha = Alpha < 0 ? 1f : Sample(pixel, Alpha);
                (int X, int Y) placed = Placed(orientation, x, y, width, height);
                texels[(placed.Y * across) + placed.X] = new Vector4(Associated && alpha is > 0f and < 1f ? stored / alpha : stored, alpha);
            }
        }
    }

    private Vector3 Colored(ReadOnlySpan<byte> pixel) =>
        Table.ToNullable() is { } table
            ? (int)Sample(pixel, Offset) switch {
                var index => table.Components is 1
                    ? new Vector3(table.Entries[index] / 255f)
                    : new Vector3(table.Entries[index * 3], table.Entries[(index * 3) + 1], table.Entries[(index * 3) + 2]) / 255f,
            }
            : Color is 1 ? new Vector3(Sample(pixel, Offset)) : new Vector3(Sample(pixel, Offset), Sample(pixel, Offset + 1), Sample(pixel, Offset + 2));

    private float Sample(ReadOnlySpan<byte> pixel, int component) =>
        pixel.Slice(component * Bits / 8, Bits / 8) switch {
            var bytes => (Bits, Floating, Table.IsSome) switch {
                (8, _, true) => bytes[0],
                (16, false, true) => BinaryPrimitives.ReadUInt16BigEndian(bytes),
                (8, _, false) => bytes[0] / (float)byte.MaxValue,
                (16, true, _) => (float)BinaryPrimitives.ReadHalfBigEndian(bytes),
                (16, false, false) => BinaryPrimitives.ReadUInt16BigEndian(bytes) / (float)ushort.MaxValue,
                (_, true, _) => BinaryPrimitives.ReadSingleBigEndian(bytes),
                _ => (float)(BinaryPrimitives.ReadUInt32BigEndian(bytes) / (double)uint.MaxValue),
            },
        };

    private static (int X, int Y) Placed(CIImageOrientation orientation, int x, int y, int width, int height) =>
        orientation switch {
            CIImageOrientation.TopRight => (width - 1 - x, y),
            CIImageOrientation.BottomRight => (width - 1 - x, height - 1 - y),
            CIImageOrientation.BottomLeft => (x, height - 1 - y),
            CIImageOrientation.LeftTop => (y, x),
            CIImageOrientation.RightTop => (height - 1 - y, x),
            CIImageOrientation.RightBottom => (height - 1 - y, width - 1 - x),
            CIImageOrientation.LeftBottom => (y, width - 1 - x),
            _ => (x, y),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Decoding {
    public static IO<PixelFrame> Read(string path, Option<string> layer = default) =>
        ImageFile.Read(path, layer)
        | @catch(static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == ImagingReason.UnknownFormat, _ => Decoded(path));

    private static IO<PixelFrame> Decoded(string path) =>
        (from source in use(IO.lift(() => Optional(CGImageSource.FromUrl(NSUrl.FromFilename(path))).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
         from held in IO.lift(Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, path))
         let index = (int)source.GetPrimaryImageIndex()
         from image in use(IO.lift(() => Optional(source.CreateImage(index, new CGImageOptions())).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
         from layout in IO.lift(SampleLayout.Of(image))
         from data in use(IO.lift(() => Optional(image.DataProvider?.CopyData()).ToFin(Fault.Of(ImagingReason.Unreadable, path))))
         from whole in IO.lift(Fault.Unless((long)data.Length >= ((image.Height - 1L) * layout.Stride) + (image.Width * layout.Pixel), ImagingReason.Unreadable, path))
         let orientation = source.GetProperties(index).Orientation ?? CIImageOrientation.TopLeft
         let turned = orientation is CIImageOrientation.LeftTop or CIImageOrientation.RightTop or CIImageOrientation.RightBottom or CIImageOrientation.LeftBottom
         from extent in IO.lift(turned ? PixelExtent.Validated((int)image.Height, (int)image.Width) : PixelExtent.Validated((int)image.Width, (int)image.Height))
         select new PixelFrame(default, extent, extent, block => layout.Filled(Bytes(data), (int)image.Width, (int)image.Height, orientation, MemoryMarshal.Cast<float, Vector4>(block)))).Bracket();

    private static unsafe ReadOnlySpan<byte> Bytes(NSData data) => new((void*)data.Bytes, (int)data.Length);
}
