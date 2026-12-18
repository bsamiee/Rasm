using System.IO.Hashing;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PixelPrecision : uint {
    UInt8 = 0,
    UInt16 = 1,
    UInt32 = 2,
    Float16 = 3,
    Float32 = 4,
    SInt16 = 5,
    SInt32 = 6,
}

public enum ChannelLayout : uint {
    R = 0,
    Rg = 1,
    Rgb = 2,
    Rgba = 3,
    Bgra = 4,
}

public enum AlphaMode : uint {
    None = 0,
    Straight = 1,
    Premultiplied = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PixelFormat(PixelPrecision Precision, ChannelLayout Layout, bool IsSrgb = false) {
    public static PixelFormat R8 { get; } = new(PixelPrecision.UInt8, ChannelLayout.R);
    public static PixelFormat R16 { get; } = new(PixelPrecision.UInt16, ChannelLayout.R);
    public static PixelFormat R16F { get; } = new(PixelPrecision.Float16, ChannelLayout.R);
    public static PixelFormat R32F { get; } = new(PixelPrecision.Float32, ChannelLayout.R);
    public static PixelFormat R32U { get; } = new(PixelPrecision.UInt32, ChannelLayout.R);
    public static PixelFormat Rg16F { get; } = new(PixelPrecision.Float16, ChannelLayout.Rg);
    public static PixelFormat Rg32F { get; } = new(PixelPrecision.Float32, ChannelLayout.Rg);
    public static PixelFormat Rgb8 { get; } = new(PixelPrecision.UInt8, ChannelLayout.Rgb);
    public static PixelFormat Rgb16 { get; } = new(PixelPrecision.UInt16, ChannelLayout.Rgb);
    public static PixelFormat Rgb16F { get; } = new(PixelPrecision.Float16, ChannelLayout.Rgb);
    public static PixelFormat Rgb32F { get; } = new(PixelPrecision.Float32, ChannelLayout.Rgb);
    public static PixelFormat Rgba8 { get; } = new(PixelPrecision.UInt8, ChannelLayout.Rgba);
    public static PixelFormat Rgba8Srgb { get; } = new(PixelPrecision.UInt8, ChannelLayout.Rgba, IsSrgb: true);
    public static PixelFormat Bgra8 { get; } = new(PixelPrecision.UInt8, ChannelLayout.Bgra);
    public static PixelFormat Bgra8Srgb { get; } = new(PixelPrecision.UInt8, ChannelLayout.Bgra, IsSrgb: true);
    public static PixelFormat Rgba16 { get; } = new(PixelPrecision.UInt16, ChannelLayout.Rgba);
    public static PixelFormat Rgba16F { get; } = new(PixelPrecision.Float16, ChannelLayout.Rgba);
    public static PixelFormat Rgba32F { get; } = new(PixelPrecision.Float32, ChannelLayout.Rgba);
    public static PixelFormat Rgba32U { get; } = new(PixelPrecision.UInt32, ChannelLayout.Rgba);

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
        ArgumentOutOfRangeException.ThrowIfLessThan(alignment, 1);
        if (!int.IsPow2(alignment)) throw new ArgumentOutOfRangeException(nameof(alignment));

        long row = (long)width * BytesPerPixel;
        long mask = alignment - 1L;
        return checked((int)((row + mask) & ~mask));
    }

    public long BufferByteLength(PixelExtent extent, int byteStride) {
        ArgumentOutOfRangeException.ThrowIfLessThan(byteStride, RowBytes(extent.Width));
        return checked((long)byteStride * extent.Height);
    }

    public PixelFormat WithAlpha()
        => Layout switch {
            ChannelLayout.R or ChannelLayout.Rg or ChannelLayout.Rgb => this with { Layout = ChannelLayout.Rgba },
            ChannelLayout.Rgba or ChannelLayout.Bgra => this,
        };

    public PixelFormat WithoutAlpha()
        => Layout switch {
            ChannelLayout.Rgba or ChannelLayout.Bgra => this with { Layout = ChannelLayout.Rgb },
            ChannelLayout.R or ChannelLayout.Rg or ChannelLayout.Rgb => this,
        };

    public PixelFormat WithPrecision(PixelPrecision precision) => this with { Precision = precision, IsSrgb = IsSrgb && precision is PixelPrecision.UInt8 };

    public void AppendDigest(XxHash128 hash) => hash.EnumValue(Precision).EnumValue(Layout).Flag(IsSrgb);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AlphaModes {
    extension(AlphaMode mode) {
        public AlphaConvention ToConvention()
            => mode switch {
                AlphaMode.Premultiplied => AlphaConvention.Associated,
                AlphaMode.None or AlphaMode.Straight => AlphaConvention.Straight,
            };
    }

    extension(AlphaConvention convention) {
        public AlphaMode ToAlphaMode() => convention == AlphaConvention.Associated ? AlphaMode.Premultiplied : AlphaMode.Straight;
    }
}
