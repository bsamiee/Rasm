using System.IO.Hashing;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PixelPrecision {
    UInt8 = 0,
    UInt16 = 1,
    UInt32 = 2,
    Float16 = 3,
    Float32 = 4,
    SInt16 = 5,
    SInt32 = 6,
}

public enum ChannelLayout {
    R = 0,
    Rg = 1,
    Rgb = 2,
    Rgba = 3,
    Bgra = 4,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PixelFormat(PixelPrecision Precision, ChannelLayout Layout, bool IsSrgb = false) {
    public int ChannelCount
        => Layout switch {
            ChannelLayout.R => 1,
            ChannelLayout.Rg => 2,
            ChannelLayout.Rgb => 3,
            ChannelLayout.Rgba or ChannelLayout.Bgra => 4,
        };

    public int ComponentBytes
        => Precision switch {
            PixelPrecision.UInt8 => 1,
            PixelPrecision.UInt16 or PixelPrecision.Float16 or PixelPrecision.SInt16 => 2,
            PixelPrecision.UInt32 or PixelPrecision.Float32 or PixelPrecision.SInt32 => 4,
        };

    public int BytesPerPixel => ChannelCount * ComponentBytes;

    public bool IsFloatingPoint => Precision is PixelPrecision.Float16 or PixelPrecision.Float32;

    public bool IsInteger => !IsFloatingPoint;

    public bool IsSigned => Precision is PixelPrecision.Float16 or PixelPrecision.Float32 or PixelPrecision.SInt16 or PixelPrecision.SInt32;

    public bool HasAlpha => Layout is ChannelLayout.Rgba or ChannelLayout.Bgra;

    public int RowBytes(int width) {
        ArgumentOutOfRangeException.ThrowIfLessThan(width, 1);
        return checked((int)((long)width * BytesPerPixel));
    }

    public int AlignedRowStride(int width, int alignment = 16) {
        ArgumentOutOfRangeException.ThrowIfLessThan(width, 1);
        return int.IsPow2(alignment)
            ? checked((int)AlignedRowBytes(width, alignment))
            : throw new ArgumentOutOfRangeException(nameof(alignment));
    }

    internal long AlignedRowBytes(int width, int alignment) => ((long)width * BytesPerPixel + alignment - 1L) & -(long)alignment;

    public long BufferByteLength(PixelExtent extent, int byteStride) {
        ArgumentOutOfRangeException.ThrowIfLessThan(byteStride, RowBytes(extent.Width));
        return checked((long)byteStride * extent.Height);
    }

    public PixelFormat WithAlpha() => HasAlpha ? this : this with { Layout = ChannelLayout.Rgba };

    public PixelFormat WithoutAlpha() => HasAlpha ? this with { Layout = ChannelLayout.Rgb } : this;

    public PixelFormat WithPrecision(PixelPrecision precision) => this with { Precision = precision, IsSrgb = IsSrgb && precision is PixelPrecision.UInt8 };

    public void AppendDigest(XxHash128 hash) => hash.EnumValue(Precision).EnumValue(Layout).Flag(IsSrgb);
}
